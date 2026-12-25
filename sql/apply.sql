-- Bootstrap of the two demo companies after provisioning (run by sql/bootstrap.sh apply,
-- inside one transaction, as the database superuser). Everything here is an operator step
-- the EstatePro API does not offer: company status, company-specific roles, staff
-- memberships and their offices. Idempotent: a second run changes nothing.
--
-- Expects (from bootstrap.sh):
--   temp table roster(email, first_name, last_name, kind, role_key, company)
--   psql variables :guided_slug, :evaluator_slug
--
-- Nothing here changes a policy, grant, role attribute or system role: the demo runs the
-- production security model unchanged.

CREATE TEMP TABLE changes (what text) ON COMMIT DROP;

CREATE TEMP TABLE demo_companies ON COMMIT DROP AS
SELECT c.id, c.slug, CASE c.slug WHEN :'guided_slug' THEN 'guided' ELSE 'evaluator' END AS variant,
       (SELECT o.id FROM offices o WHERE o.company_id = c.id AND o.is_head_office AND o.archived_at IS NULL) AS office_id
  FROM companies c WHERE c.slug IN (:'guided_slug', :'evaluator_slug');

DO $$
BEGIN
  IF (SELECT count(*) FROM demo_companies) <> 2 THEN
    RAISE EXCEPTION 'expected both demo companies to be provisioned first';
  END IF;
  IF EXISTS (SELECT 1 FROM demo_companies WHERE office_id IS NULL) THEN
    RAISE EXCEPTION 'a demo company has no head office';
  END IF;
END $$;

-- 1. Company status: the evaluator copy is read-only (the API then refuses every request
--    that is not GET/HEAD/OPTIONS); the guided company is active.
WITH s AS (
  UPDATE companies c SET status = CASE d.variant WHEN 'evaluator' THEN 'read_only' ELSE 'active' END,
                         updated_at = now(), version = c.version + 1
    FROM demo_companies d
   WHERE c.id = d.id AND c.status <> CASE d.variant WHEN 'evaluator' THEN 'read_only' ELSE 'active' END
  RETURNING c.slug, c.status)
INSERT INTO changes SELECT 'company ' || slug || ' status ' || status FROM s;

-- 2. Company-specific roles (system roles are never changed).
--    demo_seed_cashier: what the reset job needs to record and allocate fictional receipts.
--    demo_seed_settings: what the reset job needs to set the lettings settings (rent lead time,
--    payment instructions); no system role has settings.manage without far more.
--    demo_evaluator: read-only views only; no export, nothing sensitive, no audit, billing,
--    finance, privacy or KYC screens. Derived from the property manager's view permissions
--    so new view permissions do not appear without review: anything not listed is denied.
CREATE TEMP TABLE wanted_grants ON COMMIT DROP AS
SELECT 'demo_seed_cashier'::text AS role_key, k AS permission_key, 'all'::text AS scope
  FROM unnest(ARRAY['company.view', 'contact.view', 'lease.view', 'rent.view', 'payment.record', 'payment.allocate']) k
UNION ALL
SELECT 'demo_seed_settings', k, 'all' FROM unnest(ARRAY['company.view', 'settings.manage']) k
UNION ALL
SELECT 'demo_evaluator', rp.permission_key, rp.scope
  FROM role_permissions rp
  JOIN roles r ON r.id = rp.role_id AND r.is_system AND r.key = 'property_manager'
  JOIN permissions p ON p.key = rp.permission_key
 WHERE rp.permission_key LIKE '%.view'
   AND NOT p.is_sensitive
   AND rp.permission_key NOT IN ('audit.view', 'billing.view', 'finance.view', 'privacy.view', 'kyc.view');

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM wanted_grants w JOIN permissions p ON p.key = w.permission_key
              WHERE w.role_key = 'demo_evaluator' AND (p.is_sensitive OR w.permission_key NOT LIKE '%.view')) THEN
    RAISE EXCEPTION 'demo_evaluator would receive a permission that is not a plain view';
  END IF;
  IF EXISTS (SELECT 1 FROM wanted_grants w JOIN permissions p ON p.key = w.permission_key
              WHERE w.role_key IN ('demo_seed_cashier', 'demo_seed_settings') AND p.is_sensitive) THEN
    RAISE EXCEPTION 'a demo seed role would receive a sensitive permission';
  END IF;
END $$;

WITH ins AS (
  INSERT INTO roles (company_id, key, name, description, audience, is_system)
  SELECT d.id, v.key, v.name, v.description, 'staff', false
    FROM demo_companies d
   CROSS JOIN (VALUES
     ('demo_seed_cashier', 'Demo seed cashier', 'Demo reset job only: records and allocates fictional receipts.'),
     ('demo_seed_settings', 'Demo seed settings', 'Demo reset job only: sets the lettings settings.'),
     ('demo_evaluator', 'Demo evaluator (read-only)', 'Evaluator access: views only, no exports.')) v(key, name, description)
  ON CONFLICT (company_id, key) DO NOTHING
  RETURNING key)
INSERT INTO changes SELECT 'role ' || key || ' created' FROM ins;

WITH r AS (UPDATE roles SET archived_at = NULL, updated_at = now()
            WHERE company_id IN (SELECT id FROM demo_companies) AND key IN ('demo_seed_cashier', 'demo_seed_settings', 'demo_evaluator')
              AND archived_at IS NOT NULL RETURNING key)
INSERT INTO changes SELECT 'role ' || key || ' restored' FROM r;

CREATE TEMP TABLE demo_roles ON COMMIT DROP AS
SELECT r.id, r.company_id, r.key FROM roles r
 WHERE r.company_id IN (SELECT id FROM demo_companies) AND r.key IN ('demo_seed_cashier', 'demo_seed_settings', 'demo_evaluator');

WITH del AS (
  DELETE FROM role_permissions rp USING demo_roles dr
   WHERE rp.role_id = dr.id
     AND NOT EXISTS (SELECT 1 FROM wanted_grants w WHERE w.role_key = dr.key AND w.permission_key = rp.permission_key)
  RETURNING dr.key, rp.permission_key)
INSERT INTO changes SELECT 'role ' || key || ' lost ' || permission_key FROM del;

WITH up AS (
  INSERT INTO role_permissions (role_id, company_id, permission_key, scope)
  SELECT dr.id, dr.company_id, w.permission_key, w.scope
    FROM demo_roles dr JOIN wanted_grants w ON w.role_key = dr.key
  ON CONFLICT (role_id, permission_key) DO UPDATE SET scope = EXCLUDED.scope
   WHERE role_permissions.scope IS DISTINCT FROM EXCLUDED.scope
  RETURNING role_id, permission_key)
INSERT INTO changes SELECT 'grant ' || permission_key FROM up;

-- 3. Users for every staff, seed and verification identity of the roster. Portal
--    identities get their user and portal membership when they accept an invitation
--    (step 4), as in production.
CREATE TEMP TABLE staff_roster ON COMMIT DROP AS
SELECT * FROM roster WHERE kind IN ('staff', 'staff-mfa', 'seed', 'verify');

WITH ins AS (
  INSERT INTO users (email, display_name, given_name, family_name, status, locale_code)
  SELECT s.email, s.first_name || ' ' || s.last_name, s.first_name, s.last_name, 'pending', 'en'
    FROM staff_roster s
  ON CONFLICT (email) DO NOTHING
  RETURNING email)
INSERT INTO changes SELECT 'user ' || email || ' created' FROM ins;

WITH up AS (
  UPDATE users u SET display_name = s.first_name || ' ' || s.last_name, given_name = s.first_name,
                     family_name = s.last_name, updated_at = now(), version = u.version + 1
    FROM staff_roster s
   WHERE u.email = s.email
     AND (u.display_name, u.given_name, u.family_name) IS DISTINCT FROM (s.first_name || ' ' || s.last_name, s.first_name, s.last_name)
  RETURNING u.email)
INSERT INTO changes SELECT 'user ' || email || ' renamed' FROM up;

-- 4. Memberships, exactly as the roster says. Seed and verification memberships are
--    created and kept SUSPENDED: only bin/reset-window.sh activates them, for the length
--    of a reset. MFA roles carry mfa_required as well (the API requires it for them anyway).
CREATE TEMP TABLE wanted_members ON COMMIT DROP AS
SELECT d.id AS company_id, d.office_id, u.id AS user_id, s.email, s.kind,
       COALESCE(dr.id, sr.id) AS role_id, s.role_key,
       CASE WHEN s.kind IN ('seed', 'verify') THEN 'suspended' ELSE 'active' END AS status,
       s.kind = 'staff-mfa' AS mfa_required
  FROM staff_roster s
  JOIN demo_companies d ON s.company = 'both' OR s.company = d.variant
  JOIN users u ON u.email = s.email
  LEFT JOIN demo_roles dr ON dr.company_id = d.id AND dr.key = s.role_key
  LEFT JOIN roles sr ON sr.is_system AND sr.key = s.role_key AND sr.audience = 'staff';

DO $$
DECLARE missing text;
BEGIN
  SELECT string_agg(DISTINCT role_key, ', ') INTO missing FROM wanted_members WHERE role_id IS NULL;
  IF missing IS NOT NULL THEN RAISE EXCEPTION 'roster names unknown roles: %', missing; END IF;
END $$;

WITH up AS (
  INSERT INTO company_memberships (company_id, user_id, role_id, membership_type, status, mfa_required, joined_at)
  SELECT company_id, user_id, role_id, 'staff', status, mfa_required, now() FROM wanted_members
  ON CONFLICT (company_id, user_id) DO UPDATE
     SET role_id = EXCLUDED.role_id, membership_type = 'staff', contact_id = NULL, status = EXCLUDED.status,
         mfa_required = EXCLUDED.mfa_required, ended_at = NULL, updated_at = now(),
         version = company_memberships.version + 1
   WHERE (company_memberships.role_id, company_memberships.membership_type, company_memberships.status,
          company_memberships.mfa_required, company_memberships.contact_id)
         IS DISTINCT FROM (EXCLUDED.role_id, 'staff', EXCLUDED.status, EXCLUDED.mfa_required, NULL::uuid)
  RETURNING company_id, user_id, status)
INSERT INTO changes
SELECT 'membership ' || u.email || ' @ ' || d.slug || ' ' || up.status
  FROM up JOIN users u ON u.id = up.user_id JOIN demo_companies d ON d.id = up.company_id;

-- Staff memberships in the demo companies that the roster does not name are ended, except
-- evaluators (demo_evaluator in the evaluator copy), which sql/evaluators-sync.sql manages.
WITH ended AS (
  UPDATE company_memberships m SET status = 'ended', ended_at = now(), updated_at = now(), version = m.version + 1
    FROM demo_companies d
   WHERE m.company_id = d.id AND m.membership_type = 'staff' AND m.status <> 'ended'
     AND NOT EXISTS (SELECT 1 FROM wanted_members w WHERE w.company_id = m.company_id AND w.user_id = m.user_id)
     AND NOT (d.variant = 'evaluator' AND m.role_id IN (SELECT id FROM demo_roles WHERE key = 'demo_evaluator'))
  RETURNING m.user_id, d.slug)
INSERT INTO changes SELECT 'membership ' || u.email || ' @ ' || slug || ' ended (not in roster)'
  FROM ended JOIN users u ON u.id = ended.user_id;

-- 5. Every roster membership works from the head office (and only there).
WITH ins AS (
  INSERT INTO membership_offices (company_id, membership_id, office_id, is_primary)
  SELECT w.company_id, m.id, w.office_id, true
    FROM wanted_members w JOIN company_memberships m ON m.company_id = w.company_id AND m.user_id = w.user_id
  ON CONFLICT (company_id, membership_id, office_id) DO NOTHING
  RETURNING membership_id)
INSERT INTO changes SELECT 'office link ' || membership_id FROM ins;

SELECT COALESCE(string_agg(what, E'\n' ORDER BY what), 'no changes') AS bootstrap_changes FROM changes;
