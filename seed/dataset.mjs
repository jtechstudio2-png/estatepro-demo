// The fictional demonstration dataset: every person, company, address and amount here is
// invented. E-mail addresses use the reserved example.org domain; no telephone numbers,
// identity numbers, bank account numbers or real addresses. Each street address carries
// "(fictional demo address)". Dates are relative to the day of the reset, so the demo
// always shows a few months of history.
export const CURRENCY = 'GHS';

// Portal people match identities in identity/accounts.tsv (same e-mail): they accept their
// invitations through EstatePro's own invitation workflow.
export const people = {
  landlordOne: { displayName: 'Serwaa Ankrah', givenName: 'Serwaa', familyName: 'Ankrah', email: 'landlord.one@example.org', relationships: ['landlord'], portal: { identity: 'landlord.one@example.org', secret: 'seed_landlord1_password' } },
  landlordTwo: { displayName: 'Fiifi Acquah', givenName: 'Fiifi', familyName: 'Acquah', email: 'landlord.two@example.org', relationships: ['landlord'], portal: { identity: 'landlord.two@example.org', secret: 'seed_landlord2_password' } },
  tenantOne: { displayName: 'Dzifa Kumi', givenName: 'Dzifa', familyName: 'Kumi', email: 'tenant.one@example.org', relationships: ['tenant'], portal: { identity: 'tenant.one@example.org', secret: 'seed_tenant1_password' } },
  tenantTwo: { displayName: 'Ekow Lartey', givenName: 'Ekow', familyName: 'Lartey', email: 'tenant.two@example.org', relationships: ['tenant'], portal: { identity: 'tenant.two@example.org', secret: 'seed_tenant2_password' } },
  tenantThree: { displayName: 'Nana Yeboah', givenName: 'Nana', familyName: 'Yeboah', email: 'nana.yeboah@example.org', relationships: ['tenant'] },
  guarantor: { displayName: 'Kwesi Amoah', givenName: 'Kwesi', familyName: 'Amoah', email: 'kwesi.amoah@example.org', relationships: ['guarantor'] },
  seller: { displayName: 'Adjoa Frimpong', givenName: 'Adjoa', familyName: 'Frimpong', email: 'adjoa.frimpong@example.org', relationships: ['seller'] },
  buyer: { displayName: 'Kofi Asante', givenName: 'Kofi', familyName: 'Asante', email: 'kofi.asante@example.org', relationships: ['buyer'] },
  applicant: { displayName: 'Efua Owusu-Ansah', givenName: 'Efua', familyName: 'Owusu-Ansah', email: 'efua.owusu-ansah@example.org', relationships: ['applicant'] },
  plumber: { organisation: true, displayName: 'Flowright Plumbing (fictional)', email: 'jobs@flowright.example.org', relationships: ['supplier'] },
  coolingCo: { organisation: true, displayName: 'Coolbreeze Air Conditioning (fictional)', email: 'service@coolbreeze.example.org', relationships: ['supplier'] },
};

const address = (line1, dependentLocality) => ({
  countryCode: 'GH', addressLine1: line1, addressLine2: '(fictional demo address)',
  dependentLocality, locality: 'Accra', adminArea1: 'Greater Accra',
});

export const properties = {
  palmCourt: {
    name: 'Palm Court Apartments (demo)', type: 'apartment_building', address: address('14 Sunbird Close', 'Osu'),
    units: [
      { unitLabel: 'A1', bedrooms: 2, bathrooms: 2, floorLabel: 'Ground' },
      { unitLabel: 'A2', bedrooms: 2, bathrooms: 1, floorLabel: 'Ground' },
      { unitLabel: 'A3', bedrooms: 3, bathrooms: 2, floorLabel: 'First' },
      { unitLabel: 'A4', bedrooms: 1, bathrooms: 1, floorLabel: 'First' },
    ],
    owner: 'landlordOne',
  },
  kenteRow: { name: 'Kente Row Townhouse 3 (demo)', type: 'townhouse', address: address('3 Weaver Mews', 'Cantonments'), whole: { bedrooms: 3, bathrooms: 3 }, owner: 'landlordTwo' },
  lagoonVilla: { name: 'Lagoon View Villa (demo)', type: 'villa', address: address('9 Heron Ridge', 'East Legon'), whole: { bedrooms: 4, bathrooms: 4 }, owner: 'seller' },
};

export const agreements = {
  palmCourt: { property: 'palmCourt', landlord: 'landlordOne', feePercent: 10, expenseLimit: 1500, payoutDay: 10 },
  kenteRow: { property: 'kenteRow', landlord: 'landlordTwo', feePercent: 8, expenseLimit: 500, payoutDay: 15 },
};

// startMonths: lease start, months before the current month. paid: how many of the posted
// monthly charges are paid in full; a further charge is paid in part when partial is set.
export const leases = {
  a1: { property: 'palmCourt', unit: 'A1', agreement: 'palmCourt', tenant: 'tenantOne', guarantor: 'guarantor', startMonths: -5, rent: 4500, deposit: 9000, method: 'mobile_money', paidAll: true },
  a2: { property: 'palmCourt', unit: 'A2', agreement: 'palmCourt', tenant: 'tenantThree', startMonths: -3, rent: 3800, deposit: 7600, method: 'bank_transfer', unpaidLast: true, partial: 1500 },
  kente: { property: 'kenteRow', unit: null, agreement: 'kenteRow', tenant: 'tenantTwo', startMonths: -4, rent: 6000, deposit: 12000, method: 'bank_transfer', paidAll: true },
};

export const listings = {
  a3Rent: { property: 'palmCourt', unit: 'A3', listingType: 'rent', price: 5200, title: 'Three-bedroom apartment at Palm Court (demo listing)', description: 'Fictional demonstration listing. First-floor three-bedroom apartment with two bathrooms, fitted kitchen and shared parking.' },
  villaSale: { property: 'lagoonVilla', unit: null, listingType: 'sale', price: 2850000, title: 'Four-bedroom villa, Lagoon View (demo listing)', description: 'Fictional demonstration listing. Detached four-bedroom villa with garden and staff quarters.' },
};

export const settings = {
  chargeLeadDays: 7,
  paymentInstruction: 'DEMONSTRATION ONLY: this is a fictional account in a demo system. Do not send money to anyone because of this demo.',
};

export const workOrders = {
  sink: { property: 'palmCourt', unit: 'A1', lease: 'a1', title: 'Kitchen sink leaking (demo)', categoryCode: 'plumbing', description: 'Fictional demo request: the tenant reports a slow leak under the kitchen sink.', source: 'phone', reportedBy: 'tenant', priority: 'routine', supplier: 'plumber', quote: 650, finish: 'closed' },
  aircon: { property: 'kenteRow', unit: null, lease: 'kente', title: 'Bedroom air conditioner not cooling (demo)', categoryCode: 'air_conditioning', description: 'Fictional demo request: the main bedroom unit runs but does not cool.', source: 'email', reportedBy: 'tenant', priority: 'urgent', supplier: 'coolingCo', quote: 1200, finish: 'awaiting_landlord' },
  light: { property: 'palmCourt', unit: 'A2', lease: 'a2', title: 'Hallway light flickering (demo)', categoryCode: 'electrical', description: 'Fictional demo request: the hallway ceiling light flickers.', source: 'staff', reportedBy: 'me', priority: 'routine', staff: 'Edem Tetteh', finish: 'in_progress' },
};

export const tenantPortalRepair = { tenant: 'tenantOne', lease: 'a1', title: 'Bathroom extractor fan noisy (demo)', categoryCode: 'appliances', description: 'Fictional demo request reported through the tenant portal.' };

export const plannedMaintenance = { property: 'palmCourt', title: 'Standby generator service (demo)', categoryCode: 'generator_power', frequency: 'monthly', interval: 3, leadTimeDays: 14 };

export const sales = { listing: 'villaSale', buyer: 'buyer', offer: 2700000, expectedValue: 2850000, applicant: 'applicant', rentListing: 'a3Rent' };
