// Helpers for the demo seed: EstatePro API calls with the seed identities' own tokens,
// look-up-before-create, and fictional documents. Nothing here touches the database.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const E = process.env;
for (const name of ['API_URL', 'KC_URL', 'SEEDER_SECRET', 'SECRETS_DIR']) {
  if (!E[name]) throw new Error(`${name} is not set`);
}
const TOKEN_URL = `${E.KC_URL}/realms/estatepro-demo/protocol/openid-connect/token`;

export class ApiError extends Error {
  constructor(method, path, status, body) {
    super(`${method} ${path} -> ${status}: ${JSON.stringify(body)?.slice(0, 600)}`);
    this.status = status;
    this.body = body;
  }
}

/** A roster identity signed in through the seeder client (only possible inside a reset window). */
export class Identity {
  constructor(email, secretFile) {
    this.email = email;
    this.secretFile = secretFile;
    this.token = null;
    this.expires = 0;
  }

  async access() {
    if (this.token && Date.now() < this.expires - 30_000) return this.token;
    const password = readFileSync(join(E.SECRETS_DIR, this.secretFile), 'utf8').trim();
    const res = await fetch(TOKEN_URL, {
      method: 'POST',
      body: new URLSearchParams({ grant_type: 'password', client_id: 'estatepro-seeder', client_secret: E.SEEDER_SECRET, username: this.email, password }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.access_token) throw new Error(`${this.email} cannot sign in (${res.status} ${body.error ?? ''}): is the reset window open?`);
    this.token = body.access_token;
    this.expires = Date.now() + body.expires_in * 1000;
    return this.token;
  }

  async call(method, path, { company, body, headers = {}, ok = [200, 201, 204] } = {}) {
    const init = { method, headers: { accept: 'application/json', authorization: `Bearer ${await this.access()}`, ...headers } };
    if (company) init.headers['x-company-id'] = company;
    if (body !== undefined) {
      init.headers['content-type'] = 'application/json';
      init.body = JSON.stringify(body);
    }
    let res;
    for (let attempt = 0; ; attempt += 1) {
      try {
        res = await fetch(`${E.API_URL}/api/v1/${path}`, init);
        break;
      } catch (error) {
        // An idle keep-alive connection the server had closed: the request never arrived.
        if (error?.cause?.code !== 'UND_ERR_SOCKET' || attempt > 0) throw error;
      }
    }
    const text = await res.text();
    let json = null;
    try { json = text ? JSON.parse(text) : null; } catch { json = text; }
    if (!ok.includes(res.status)) throw new ApiError(method, path, res.status, json);
    return { status: res.status, body: json, etag: res.headers.get('etag') };
  }

  /** Every item of a cursor-paged list. */
  async list(path, company, query = {}) {
    const items = [];
    let cursor;
    do {
      const params = new URLSearchParams({ ...query, limit: '100', ...(cursor ? { cursor } : {}) });
      const { body } = await this.call('GET', `${path}?${params}`, { company });
      const page = Array.isArray(body) ? body : (body.data ?? body.items ?? []);
      items.push(...page);
      cursor = Array.isArray(body) ? null : (body.nextCursor ?? body.meta?.nextCursor ?? body.page?.nextCursor ?? null);
    } while (cursor);
    return items;
  }
}

/** Returns the first item the finder returns, else creates one. */
export async function findOrCreate(label, find, create, log) {
  const found = await find();
  if (found) return found;
  const created = await create();
  log?.(`created ${label}`);
  return created;
}

export const money = (amount, currency = 'GHS') => ({ amount: Number(amount).toFixed(2), currency });
export const sha256Hex = (buffer) => createHash('sha256').update(buffer).digest('hex');

/** Date helpers in the company's zone (Africa/Accra is UTC all year). */
export function isoDate(date) { return date.toISOString().slice(0, 10); }
export function monthStart(offsetMonths, from = new Date()) {
  return isoDate(new Date(Date.UTC(from.getUTCFullYear(), from.getUTCMonth() + offsetMonths, 1)));
}
export function addDays(iso, days) {
  const d = new Date(`${iso}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + days);
  return isoDate(d);
}
export function addMonths(iso, months) {
  const d = new Date(`${iso}T00:00:00Z`);
  return isoDate(new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + months, d.getUTCDate())));
}

/**
 * A one-page PDF that states on its face that it is a fictional demonstration document.
 * Plain text, no scripts, no forms, no links: passes EstatePro's document checks.
 */
export function fictionalPdf(title, lines) {
  const esc = (s) => s.replace(/[\\()]/g, (c) => `\\${c}`).replace(/[^\x20-\x7e]/g, '-');
  const text = [
    'BT /F1 20 Tf 60 780 Td', `(${esc(title)}) Tj`,
    '/F1 12 Tf 0 -30 Td', '(FICTIONAL DEMONSTRATION DOCUMENT - EstatePro demo only.) Tj',
    '0 -18 Td', '(Not a real agreement, invoice or record. All names and amounts are invented.) Tj',
    ...lines.flatMap((line) => ['0 -18 Td', `(${esc(line)}) Tj`]),
    'ET',
  ].join('\n');
  const objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [4 0 R] /Count 1 >>',
    '<< /Producer (EstatePro demo seed) /Title (Fictional demonstration document) >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 6 0 R >> >> /Contents 5 0 R >>',
    `<< /Length ${Buffer.byteLength(text, 'latin1')} >>\nstream\n${text}\nendstream`,
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
  ];
  let out = '%PDF-1.7\n';
  const offsets = [];
  objects.forEach((body, i) => {
    offsets.push(Buffer.byteLength(out, 'latin1'));
    out += `${i + 1} 0 obj\n${body}\nendobj\n`;
  });
  const xrefAt = Buffer.byteLength(out, 'latin1');
  out += `xref\n0 ${objects.length + 1}\n0000000000 65535 f \n${offsets.map((o) => `${String(o).padStart(10, '0')} 00000 n \n`).join('')}`;
  out += `trailer\n<< /Size ${objects.length + 1} /Root 1 0 R /Info 3 0 R >>\nstartxref\n${xrefAt}\n%%EOF\n`;
  return Buffer.from(out, 'latin1');
}

export const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
