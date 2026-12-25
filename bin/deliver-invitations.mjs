#!/usr/bin/env node
// Local capture of portal invitations: the demo's stand-in for message delivery, which this
// EstatePro release does not have (Phase 12). EstatePro writes each invitation to its outbox;
// delivery is meant to issue the link's token (PortalInvitationsService.issueToken, the
// application's own code, as its tests call it) and send the link. Here the link is WRITTEN
// TO A LOCAL FILE instead: nothing is sent, and this program opens no connection but the
// database (as the runtime role estatepro_app, so row-level security applies).
//
//   node bin/deliver-invitations.mjs COMPANY_ID...
// Environment: DATABASE_URL (estatepro_app), CAPTURE_DIR (created mode 700), API_DIST,
// DEMO_PUBLIC_URL (default https://demo.example.test; only written into the captured link).
// Only invitations whose token has never been issued are delivered, so a run after a
// successful one changes nothing, and a link already captured stays valid.
import { chmodSync, mkdirSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const E = process.env;
const companies = process.argv.slice(2);
if (companies.length === 0 || !E.DATABASE_URL || !E.CAPTURE_DIR || !E.API_DIST) {
  console.error('usage: DATABASE_URL=… CAPTURE_DIR=… API_DIST=… deliver-invitations.mjs COMPANY_ID...');
  process.exit(2);
}
const dist = (path) => pathToFileURL(resolve(E.API_DIST, path)).href;
const { createKysely, TenantDb } = await import(dist('database/database.module.js'));
const { PortalInvitationsService } = await import(dist('portal/portal-invitations.service.js'));

const db = createKysely(E.DATABASE_URL, 2, 'estatepro-demo-invitation-capture');
const tenantDb = new TenantDb(db);
// issueToken uses only the tenant database; the other collaborators are for other methods.
const invitations = new PortalInvitationsService(undefined, undefined, undefined, tenantDb, undefined);
const base = (E.DEMO_PUBLIC_URL ?? 'https://demo.example.test').replace(/\/$/, '');
mkdirSync(E.CAPTURE_DIR, { recursive: true, mode: 0o700 });
chmodSync(E.CAPTURE_DIR, 0o700);

let captured = 0;
try {
  for (const companyId of companies) {
    const open = await tenantDb.run({ companyId, userId: '' }, (tx) =>
      tx
        .selectFrom('invitations as i')
        .innerJoin('outboxEvents as o', (join) => join.onRef('o.aggregateId', '=', 'i.id').on('o.eventType', '=', 'portal.invitation_created'))
        .select(['i.id', 'i.email', 'i.portal', 'i.expiresAt'])
        .where('i.issuedAt', 'is', null)
        .where('i.acceptedAt', 'is', null)
        .where('i.revokedAt', 'is', null)
        .where('i.expiresAt', '>', new Date())
        .where('i.portal', 'is not', null)
        .orderBy('i.createdAt')
        .execute(),
    );
    for (const invitation of open) {
      const token = await invitations.issueToken(companyId, invitation.id);
      const file = join(E.CAPTURE_DIR, `${invitation.email.toLowerCase()}--${invitation.id}.txt`);
      writeFileSync(
        file,
        [
          'CAPTURED LOCALLY - NOT SENT (EstatePro demo; message delivery is not part of this release)',
          `To: ${invitation.email}`,
          `Subject: Your ${invitation.portal} portal invitation`,
          `Link: ${base}/portal-invitation?token=${encodeURIComponent(token)}`,
          `Token: ${token}`,
          `Expires: ${invitation.expiresAt.toISOString()}`,
          '',
        ].join('\n'),
        { mode: 0o600 },
      );
      console.log(`captured (not sent): ${invitation.portal} invitation for ${invitation.email}`);
      captured += 1;
    }
  }
  console.log(`invitations captured: ${captured}`);
} finally {
  await db.destroy();
}
