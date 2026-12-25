#!/usr/bin/env node
// Seeds the fictional dataset (seed/dataset.mjs) into the demo companies THROUGH THE
// ESTATEPRO API, as the seed identities, inside a reset window (bin/seed-demo.sh). Every
// record goes through the API's own validation, permissions and business rules; nothing is
// written to the database directly. Each record is looked up by a natural key before it is
// created and each workflow step checks the record's current state first, so a run that
// stopped part-way is completed by running again, without duplicates.
//   node seed/seed.mjs data COMPANY_ID...     staff-side records and portal invitations
//   node seed/seed.mjs portal COMPANY_ID...   portal users accept their captured invitations
//                                               and use the portals (needs the capture step)
// Seed identities: seed.pm (property_manager), seed.sales (sales_manager), seed.cashier
// (demo_seed_cashier: receipts only), seed.settings (demo_seed_settings: lettings settings only).
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Identity, ApiError, findOrCreate, money, sha256Hex, fictionalPdf, monthStart, addDays, addMonths, isoDate, sleep } from './lib.mjs';
import * as D from './dataset.mjs';

const [phase, ...ids] = process.argv.slice(2);
if (!['data', 'portal'].includes(phase) || ids.length === 0) {
  console.error('usage: seed.mjs data|portal COMPANY_ID...');
  process.exit(2);
}
const pm = new Identity('seed.pm@example.com', 'seed_pm_password');
const sales = new Identity('seed.sales@example.com', 'seed_sales_password');
const cashier = new Identity('seed.cashier@example.com', 'seed_cashier_password');
const settingsId = new Identity('seed.settings@example.com', 'seed_settings_password');
const today = isoDate(new Date());

async function companyIds() {
  const { body } = await pm.call('GET', 'me');
  return ids.map((id) => {
    const m = body.memberships.find((x) => x.companyId === id);
    if (!m) throw new Error(`seed.pm has no active membership in company ${id}: is the reset window open?`);
    return { slug: m.companyName, id };
  });
}

/** A workflow action on a record, sent with the record's current version (If-Match). */
async function transition(who, company, recordPath, action, body) {
  const record = (await who.call('GET', recordPath, { company })).body;
  return (await who.call('POST', `${recordPath}/${action}`, { company, body, headers: { 'if-match': `"${record.version}"` } })).body;
}

// ------------------------------------------------------------------ documents
async function uploadPdf(who, company, entityType, entityId, documentTypeCode, title, lines) {
  const existing = (await who.call('GET', `${entityPath(entityType, entityId)}/documents`, { company })).body;
  const list = Array.isArray(existing) ? existing : existing.data;
  const same = list.find((d) => d.title === title && d.scanStatus !== 'infected' && d.scanStatus !== 'failed');
  if (same) return waitClean(who, company, same.id);
  const file = fictionalPdf(title, lines);
  const ticket = (await who.call('POST', 'documents/uploads', { company, body: {
    entityType, entityId, title, documentTypeCode, isSigned: documentTypeCode === 'lease' || documentTypeCode === 'management_agreement',
    fileName: `${title.toLowerCase().replace(/[^a-z0-9]+/g, '-')}.pdf`, contentType: 'application/pdf', size: file.length, sha256: sha256Hex(file),
  } })).body;
  const put = await fetch(ticket.uploadUrl, { method: 'PUT', headers: { 'content-type': 'application/pdf' }, body: file });
  if (!put.ok) throw new Error(`upload of ${title} to storage failed: ${put.status}`);
  const confirmed = (await who.call('POST', `documents/uploads/${ticket.id}/confirm`, { company })).body;
  return waitClean(who, company, confirmed.id);
}
function entityPath(entityType, id) {
  return { lease: `leases/${id}`, management_agreement: `management-agreements/${id}`, maintenance_request: `work-orders/${id}`, contact: `suppliers/${id}`, inspection: `inspections/${id}` }[entityType];
}
async function waitClean(who, company, documentId) {
  for (let i = 0; i < 120; i += 1) {
    const doc = (await who.call('GET', `documents/${documentId}`, { company })).body;
    if (doc.scanStatus === 'clean') return doc.id;
    if (!['pending', 'scanning', 'uploaded'].includes(doc.scanStatus)) throw new Error(`document ${documentId} scan ended ${doc.scanStatus}`);
    await sleep(1000);
  }
  throw new Error(`document ${documentId} was not scanned within 2 minutes: is the worker running?`);
}

// ------------------------------------------------------------------ staff-side data
async function seedCompany(c) {
  const log = (msg) => console.log(`[${c.slug}] ${msg}`);
  const company = c.id;
  const office = (await pm.call('GET', 'offices', { company })).body.data[0];
  const members = (await pm.call('GET', 'members', { company })).body.data;
  const member = (name) => {
    const m = members.find((x) => x.displayName === name);
    if (!m) throw new Error(`no member named ${name} in ${c.slug}`);
    return m.membershipId;
  };

  // Lettings settings (seed.settings: company.view + settings.manage only).
  const banks = (await cashier.call('GET', 'bank-accounts', { company })).body.data;
  const bank = banks.find((b) => b.name === 'Client account (fictional, demo only)');
  if (!bank) throw new Error(`the fictional bank account is missing in ${c.slug}: run sql/bootstrap.sh apply first`);
  const current = (await pm.call('GET', 'settings/lettings', { company })).body; // reading needs lease.view
  const instructions = [{ bankAccountId: bank.id, text: D.settings.paymentInstruction }];
  const have = (current.paymentInstructions ?? []).map((i) => ({ bankAccountId: i.bankAccountId, text: i.text }));
  if (current.chargeLeadDays !== D.settings.chargeLeadDays || JSON.stringify(have) !== JSON.stringify(instructions)) {
    await settingsId.call('PUT', 'settings/lettings', { company, body: {
      chargeLeadDays: D.settings.chargeLeadDays, requireSignedLease: current.requireSignedLease, arrearsSteps: current.arrearsSteps,
      inspectionAreas: current.inspectionAreas, paymentInstructions: instructions,
    } });
    log('lettings settings set (charge lead time, fictional payment instruction)');
  }

  // Contacts.
  const contacts = {};
  for (const [key, p] of Object.entries(D.people)) {
    contacts[key] = await findOrCreate(`contact ${p.displayName}`, async () => {
      const found = await pm.list('contacts', company, { q: p.email });
      // Lists never show e-mail addresses: the search matches on it, the name confirms.
      return found.find((x) => x.displayName === p.displayName && !x.archivedAt);
    }, async () => (await pm.call('POST', 'contacts', { company, body: {
      contactType: p.organisation ? 'organisation' : 'person', displayName: p.displayName,
      ...(p.organisation ? { organisationName: p.displayName } : { givenName: p.givenName, familyName: p.familyName }),
      primaryEmail: p.email, officeId: office.id, relationships: p.relationships, // no confirmNotDuplicate: EstatePro's duplicate check stays on
      notes: 'Fictional person created for the EstatePro demo.',
    } })).body, log);
  }

  // Properties, units, ownerships.
  const types = (await pm.call('GET', 'property-types', { company })).body;
  const typeList = Array.isArray(types) ? types : types.data;
  const props = {};
  for (const [key, p] of Object.entries(D.properties)) {
    const type = typeList.find((t) => t.code === p.type);
    if (!type) throw new Error(`property type ${p.type} not found`);
    const prop = await findOrCreate(`property ${p.name}`, async () => (await pm.list('properties', company, { q: p.name })).find((x) => x.name === p.name),
      async () => (await pm.call('POST', 'properties', { company, body: { name: p.name, propertyTypeId: type.id, officeId: office.id, createWholePropertyUnit: Boolean(p.whole), address: p.address } })).body, log);
    let units = (await pm.call('GET', `properties/${prop.id}/units`, { company })).body;
    units = Array.isArray(units) ? units : units.data;
    for (const u of p.units ?? []) {
      if (!units.find((x) => x.unitLabel === u.unitLabel)) {
        units.push((await pm.call('POST', `properties/${prop.id}/units`, { company, body: u })).body);
        log(`created unit ${p.name} ${u.unitLabel}`);
      }
    }
    if (p.whole) {
      const whole = units.find((x) => x.isWholeProperty);
      if (whole && (whole.bedrooms !== p.whole.bedrooms)) await pm.call('PATCH', `units/${whole.id}`, { company, body: p.whole, headers: { 'if-match': `"${whole.version}"` } });
    }
    let owners = (await pm.call('GET', `properties/${prop.id}/ownerships`, { company })).body;
    owners = Array.isArray(owners) ? owners : owners.data;
    if (!owners.find((o) => o.owner.id === contacts[p.owner].id && o.current)) {
      await pm.call('POST', `properties/${prop.id}/ownerships`, { company, body: { ownerContactId: contacts[p.owner].id, ownershipType: 'legal_owner', sharePercent: 100, effectiveFrom: monthStart(-24) } });
      log(`ownership ${p.name} -> ${D.people[p.owner].displayName}`);
    }
    props[key] = { ...prop, units, unit: (label) => (label ? units.find((x) => x.unitLabel === label) : units.find((x) => x.isWholeProperty)) };
  }

  // Management agreements, activated with a signed (fictional) agreement document.
  const agreementIds = {};
  for (const [key, a] of Object.entries(D.agreements)) {
    const prop = props[a.property];
    let agreement = await findOrCreate(`management agreement ${prop.name}`, async () => (await pm.list('management-agreements', company, { 'filter[propertyId]': prop.id, 'filter[landlordContactId]': contacts[a.landlord].id }))
      .find((x) => ['draft', 'active'].includes(x.status)),
    async () => (await pm.call('POST', 'management-agreements', { company, body: {
      landlordContactId: contacts[a.landlord].id, propertyId: prop.id, serviceLevel: 'fully_managed', currencyCode: D.CURRENCY,
      feeBasis: 'percent_of_rent_collected', feePercent: a.feePercent, expenseApprovalLimit: money(a.expenseLimit), payoutFrequency: 'monthly',
      payoutDay: a.payoutDay, startDate: monthStart(-7), noticePeriodDays: 90,
    } })).body, log);
    if (agreement.status === 'draft') {
      const doc = await uploadPdf(pm, company, 'management_agreement', agreement.id, 'management_agreement', `Management agreement ${prop.name}`,
        [`Landlord: ${D.people[a.landlord].displayName} (fictional)`, `Property: ${prop.name}`, `Fee: ${a.feePercent}% of rent collected`]);
      agreement = await transition(pm, company, `management-agreements/${agreement.id}`, 'activate', { documentId: doc });
      log(`management agreement ${prop.name} active`);
    }
    agreementIds[key] = agreement.id;
  }

  // Leases: created, sent for signature, activated with a signed (fictional) lease.
  const leaseIds = {};
  for (const [key, l] of Object.entries(D.leases)) {
    const prop = props[l.property];
    const unit = prop.unit(l.unit);
    const start = monthStart(l.startMonths);
    let lease = await findOrCreate(`lease ${prop.name} ${l.unit ?? ''}`, async () => (await pm.list('leases', company, { 'filter[unitId]': unit.id }))
      .find((x) => ['draft', 'pending_signature', 'active'].includes(x.status)),
    async () => (await pm.call('POST', 'leases', { company, body: {
      unitId: unit.id, managementAgreementId: agreementIds[l.agreement], leaseType: 'fixed_term', usage: 'residential',
      startDate: start, endDate: addDays(addMonths(start, 12), -1), rent: money(l.rent), rentFrequency: 'monthly', rentDueDay: 1,
      deposit: money(l.deposit), noticePeriodDays: 30,
      parties: [{ contactId: contacts[l.tenant].id, partyRole: 'tenant', isPrimary: true }, ...(l.guarantor ? [{ contactId: contacts[l.guarantor].id, partyRole: 'guarantor' }] : [])],
    } })).body, log);
    if (lease.status === 'draft') {
      lease = await transition(pm, company, `leases/${lease.id}`, 'send-for-signature');
    }
    if (lease.status === 'pending_signature') {
      const doc = await uploadPdf(pm, company, 'lease', lease.id, 'lease', `Tenancy agreement ${prop.name} ${l.unit ?? ''}`.trim(),
        [`Tenant: ${D.people[l.tenant].displayName} (fictional)`, `Rent: GHS ${l.rent} per month (fictional)`, `Term: ${start} for 12 months`]);
      lease = await transition(pm, company, `leases/${lease.id}`, 'activate', { documentId: doc, signedOn: addDays(start, -7), moveInDate: start });
      log(`lease ${prop.name} ${l.unit ?? ''} active`);
    }
    leaseIds[key] = lease.id;
  }

  // Receipts (seed.cashier: payment.record and payment.allocate only), into the fictional
  // client account, each allocated to its own rent charge. Deterministic idempotency keys.
  for (const [key, l] of Object.entries(D.leases)) {
    const charges = (await cashier.list('rent-charges', company, { 'filter[leaseId]': leaseIds[key] })).filter((ch) => ch.dueDate <= today && ch.status !== 'cancelled')
      .sort((x, y) => x.dueDate.localeCompare(y.dueDate));
    // The list shows the current month unless a window is given.
    const payments = await cashier.list('payments', company, { 'filter[leaseId]': leaseIds[key], 'filter[receivedOn][gte]': addMonths(today, -24), 'filter[receivedOn][lte]': today });
    for (const [index, charge] of charges.entries()) {
      const last = index === charges.length - 1;
      if (l.unpaidLast && last && !l.partial) continue;
      const amount = l.unpaidLast && last ? l.partial : Number(charge.amount.amount ?? charge.amount);
      const receivedOn = addDays(charge.dueDate, 2) <= today ? addDays(charge.dueDate, 2) : today;
      let payment = payments.find((p) => p.receivedOn === receivedOn && Number(p.amount.amount) === amount);
      if (!payment) {
        payment = (await cashier.call('POST', 'payments', { company, headers: { 'idempotency-key': `demo-seed-${c.id}-${key}-${charge.dueDate}` }, body: {
          payerContactId: contacts[l.tenant].id, leaseId: leaseIds[key], bankAccountId: bank.id, methodCode: l.method,
          amount: money(amount), receivedOn, notes: 'Fictional demo receipt: no money moved.',
        } })).body;
        log(`receipt ${key} ${receivedOn} GHS ${amount}`);
      }
      const allocations = (await cashier.call('GET', `payments/${payment.id}/allocations`, { company })).body;
      if (Number(allocations.payment.unallocated.amount) > 0) {
        await cashier.call('POST', `payments/${payment.id}/allocations`, { company, body: { allocatedOn: receivedOn, lines: [{ rentChargeId: charge.id, amount: money(amount) }] } });
      }
    }
  }

  // Listings, published; leads; a sale deal with a viewing and an offer.
  const listingIds = {};
  const agent = member('Akosua Mensah');
  for (const [key, l] of Object.entries(D.listings)) {
    const unit = props[l.property].unit(l.unit);
    let listing = await findOrCreate(`listing ${l.title}`, async () => (await pm.list('listings', company, { 'filter[unitId]': unit.id, 'filter[listingType]': l.listingType }))
      .find((x) => x.title === l.title && !x.archivedAt),
    async () => (await pm.call('POST', 'listings', { company, body: {
      unitId: unit.id, listingType: l.listingType, price: money(l.price), title: l.title, description: l.description, agentMembershipId: agent,
      ...(l.listingType === 'rent' ? { rentFrequency: 'monthly', availableFrom: today } : {}),
    } })).body, log);
    if (!listing.isPublished && listing.status !== 'active') {
      listing = await transition(pm, company, `listings/${listing.id}`, 'publish');
      log(`listing published: ${l.title}`);
    }
    listingIds[key] = listing.id;
  }
  const villa = listingIds[D.sales.listing];
  const buyer = contacts[D.sales.buyer];
  const lead = await findOrCreate('lead (buyer, villa)', async () => (await sales.list('leads', company, { 'filter[contactId]': buyer.id }))[0],
    async () => (await sales.call('POST', 'leads', { company, body: { contactId: buyer.id, leadType: 'buy', sourceCode: 'website', listingId: villa, message: 'Fictional enquiry: interested in viewing the villa.' } })).body, log);
  await findOrCreate('lead (applicant, apartment)', async () => (await sales.list('leads', company, { 'filter[contactId]': contacts[D.sales.applicant].id }))[0],
    async () => (await sales.call('POST', 'leads', { company, body: { contactId: contacts[D.sales.applicant].id, leadType: 'rent', sourceCode: 'property_portal', listingId: listingIds[D.sales.rentListing], message: 'Fictional enquiry about the three-bedroom apartment.' } })).body, log);
  let deal = (await sales.list('deals', company, { 'filter[contactId]': buyer.id }))[0];
  if (!deal) {
    const converted = await transition(sales, company, `leads/${lead.id}`, 'convert', { listingId: villa, ownerMembershipId: agent, expectedValue: money(D.sales.expectedValue) });
    deal = converted.deal ?? converted;
    log('lead converted to a sale deal');
  }
  const viewings = await sales.list('viewings', company, { 'filter[dealId]': deal.id });
  if (viewings.length === 0) {
    const day = addDays(today, 3);
    await sales.call('POST', 'viewings', { company, body: { listingId: villa, dealId: deal.id, agentMembershipId: agent, viewingType: 'in_person', scheduledStart: `${day}T10:00:00Z`, scheduledEnd: `${day}T11:00:00Z`, attendeeContactIds: [buyer.id], confirmed: true } });
    log('viewing booked');
  }
  const offers = await sales.list('offers', company, { 'filter[dealId]': deal.id });
  if (offers.length === 0) {
    await sales.call('POST', 'offers', { company, body: { dealId: deal.id, offeredByContactId: buyer.id, direction: 'from_buyer', amount: money(D.sales.offer), conditions: 'Fictional offer, subject to survey.' } });
    log('offer recorded');
  }

  // Suppliers' insurance (fictional certificates), then work orders through their workflows.
  for (const key of ['plumber', 'coolingCo']) {
    const supplier = (await pm.list('suppliers', company, { 'filter[contactId]': contacts[key].id }))[0];
    if (!supplier || !['valid', 'expiring'].includes(supplier.insurance?.status ?? supplier.insuranceStatus)) {
      const doc = await uploadPdf(pm, company, 'contact', contacts[key].id, 'insurance', `Insurance certificate ${D.people[key].displayName}`, ['Public liability cover (fictional).']);
      await pm.call('POST', `suppliers/${contacts[key].id}/insurance`, { company, body: { documentId: doc, expiresOn: addMonths(today, 11) } });
      log(`insurance recorded for ${D.people[key].displayName}`);
    }
  }
  for (const [key, w] of Object.entries(D.workOrders)) {
    await workOrder(company, log, key, w, { props, contacts, leaseIds, member });
  }

  // Planned maintenance and an inspection.
  const pmProp = props[D.plannedMaintenance.property];
  if (!(await pm.list('planned-maintenance', company, { 'filter[propertyId]': pmProp.id })).find((x) => x.title === D.plannedMaintenance.title)) {
    const p = D.plannedMaintenance;
    await pm.call('POST', 'planned-maintenance', { company, body: { propertyId: pmProp.id, title: p.title, categoryCode: p.categoryCode, frequency: p.frequency, interval: p.interval, startsOn: monthStart(1), leadTimeDays: p.leadTimeDays, priorityCode: 'planned' } });
    log('planned maintenance schedule created');
  }
  if ((await pm.list('inspections', company, { 'filter[leaseId]': leaseIds.a1 })).length === 0) {
    await pm.call('POST', 'inspections', { company, body: { propertyId: props.palmCourt.id, unitId: props.palmCourt.unit('A1').id, leaseId: leaseIds.a1, inspectionType: 'periodic', scheduledAt: `${addDays(today, 14)}T09:00:00Z` } });
    log('periodic inspection scheduled');
  }

  // Portal invitations (EstatePro's invitation workflow; delivery is the local capture).
  for (const [key, p] of Object.entries(D.people)) {
    if (!p.portal) continue;
    try {
      await pm.call('POST', `contacts/${contacts[key].id}/portal-invitations`, { company, body: {} });
      log(`portal invitation created for ${p.displayName}`);
    } catch (error) {
      // 409: an open invitation or portal access already exists (a re-run): nothing to do.
      if (!(error instanceof ApiError && error.status === 409)) throw error;
    }
  }
}

async function workOrder(company, log, key, w, { props, contacts, leaseIds, member }) {
  const prop = props[w.property];
  const unit = prop.unit(w.unit);
  let wo = await findOrCreate(`work order ${w.title}`, async () => (await pm.list('work-orders', company, { 'filter[propertyId]': prop.id, q: w.title })).find((x) => x.title === w.title),
    async () => (await pm.call('POST', 'work-orders', { company, body: {
      propertyId: prop.id, unitId: unit.id, leaseId: leaseIds[w.lease], reportedBy: { kind: w.reportedBy }, source: w.source,
      categoryCode: w.categoryCode, title: w.title, description: w.description, permissionToEnter: true,
    } })).body, log);
  const get = async () => (wo = (await pm.call('GET', `work-orders/${wo.id}`, { company })).body);
  const act = async (path, body) => { await get(); await pm.call('POST', `work-orders/${wo.id}/${path}`, { company, body, headers: { 'if-match': `"${wo.version}"` } }); return get(); };
  await get();
  if (wo.status === 'reported' && !wo.triagedAt) {
    await act('triage', { priorityCode: w.priority });
    log(`work order triaged: ${w.title}`);
  }
  if (wo.status === 'reported' && !wo.activeAssignment) {
    const day = addDays(today, w.finish === 'closed' ? -6 : 1);
    const slot = { scheduledStart: `${day}T09:00:00Z`, scheduledEnd: `${day}T12:00:00Z` };
    await act('assignments', w.supplier ? { supplierContactId: contacts[w.supplier].id, ...slot } : { membershipId: member(w.staff), ...slot });
    log(`work order assigned: ${w.title}`);
  }
  if (w.supplier && wo.status === 'assigned') {
    const quotes = await pm.list(`work-orders/${wo.id}/quotes`, company);
    if (!quotes.find((q) => q.status === 'accepted')) {
      let quote = quotes.find((q) => q.status === 'submitted');
      if (!quote) {
        const qdoc = await uploadPdf(pm, company, 'maintenance_request', wo.id, 'quote', `Quote ${D.people[w.supplier].displayName} ${w.title}`, [`Amount: GHS ${w.quote} (fictional)`]);
        await pm.call('POST', `work-orders/${wo.id}/quotes`, { company, body: { supplierContactId: contacts[w.supplier].id, amount: money(w.quote), documentId: qdoc, validUntil: addDays(today, 30), notes: 'Fictional quote.' } });
        quote = (await pm.list(`work-orders/${wo.id}/quotes`, company)).find((q) => q.status === 'submitted');
      }
      await act(`quotes/${quote.id}/accept`);
      log(`quote accepted: ${w.title}`);
    }
    if (w.finish === 'awaiting_landlord' && wo.approvalStatus !== 'pending' && wo.approvalStatus !== 'approved') {
      await act('approval-requests', {});
      log(`landlord approval requested: ${w.title}`);
    }
  }
  if (w.finish === 'awaiting_landlord') return;
  if (wo.status === 'assigned') {
    await act('start');
    await act('work-logs', { labourMinutes: 90, notes: 'Fictional work log.' });
    await act('updates', { body: 'Demo update: work has started.', visibility: 'tenant' });
    log(`work started: ${w.title}`);
  }
  if (w.finish === 'in_progress') return;
  if (wo.status === 'in_progress') {
    const invoice = await uploadPdf(pm, company, 'maintenance_request', wo.id, 'invoice', `Invoice ${D.people[w.supplier].displayName} ${w.title}`, [`Amount: GHS ${w.quote} (fictional)`]);
    await act('complete', { note: 'Demo: repaired and checked.', invoiceDocumentId: invoice });
    log(`work completed: ${w.title}`);
  }
  if (wo.status === 'completed') {
    await act('close', { actualCost: money(w.quote), costResponsibility: 'landlord' });
    log(`work order closed: ${w.title}`);
  }
}

// ------------------------------------------------------------------ portal side
async function portalPhase(c) {
  const log = (msg) => console.log(`[${c.slug}] ${msg}`);
  const captured = readdirSync(process.env.CAPTURE_DIR).filter((f) => f.endsWith('.txt'));
  for (const [key, p] of Object.entries(D.people)) {
    if (!p.portal) continue;
    const who = new Identity(p.portal.identity, p.portal.secret);
    // Before a first acceptance the person has no EstatePro account: /me answers 403.
    const memberships = async () => (await who.call('GET', 'me', { ok: [200, 403] })).body.memberships ?? [];
    const member = (m) => m.companyId === c.id && m.membershipType === 'portal';
    if ((await memberships()).some(member)) continue;
    // The newest captured link for this person in this company that has not been used.
    let accepted = false;
    for (const file of captured.filter((f) => f.startsWith(`${p.email}--`)).sort().reverse()) {
      const token = /^Token: (.+)$/m.exec(readFileSync(join(process.env.CAPTURE_DIR, file), 'utf8'))?.[1];
      try {
        const res = await who.call('POST', 'portal-invitations/accept', { body: { token } });
        if (res.body.companyId && res.body.companyId !== c.id) continue;
        accepted = true;
        log(`${p.displayName} accepted the portal invitation`);
        break;
      } catch (error) {
        if (!(error instanceof ApiError) || ![400, 404, 409, 410, 422].includes(error.status)) throw error;
      }
    }
    if (!accepted && !(await memberships()).some(member)) {
      throw new Error(`${p.displayName} has no usable captured invitation for ${c.slug}`);
    }
  }
  // The tenant reports a repair through the tenant portal.
  const t = D.people[D.tenantPortalRepair.tenant];
  const tenant = new Identity(t.portal.identity, t.portal.secret);
  const mine = await tenant.list('portal/tenant/repairs', c.id);
  if (!mine.find((r) => r.title === D.tenantPortalRepair.title)) {
    const home = (await tenant.call('GET', 'portal/tenant/home', { company: c.id })).body;
    const leaseId = (home.leases ?? [])[0]?.id ?? home.lease?.id;
    await tenant.call('POST', 'portal/tenant/repairs', { company: c.id, body: { leaseId, categoryCode: D.tenantPortalRepair.categoryCode, title: D.tenantPortalRepair.title, description: D.tenantPortalRepair.description, permissionToEnter: true } });
    log('tenant reported a repair through the portal');
  }
  // The landlord's cost approval (work order "aircon") is left pending on purpose, so the demo
  // can show it: the landlord decides in the landlord portal, which EstatePro opens only after
  // a sign-in with a second factor. The seed has no second factor and does not decide for them.
}

const companies = await companyIds();
for (const c of companies) {
  if (phase === 'data') await seedCompany(c);
  else await portalPhase(c);
}
console.log(`seed ${phase}: done for ${companies.map((c) => c.slug).join(', ')}`);
