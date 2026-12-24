-- Makes the evaluator memberships of the evaluator copy exactly the list given (temp table
-- evaluators(email, name), from Keycloak's evaluators-active): listed people get an active
-- demo_evaluator membership at the head office; every other demo_evaluator membership that
-- is not a roster identity is suspended. Run every minute by bin/enforce-access.sh and
-- after every reset. Idempotent.
CREATE TEMP TABLE sync_changes (what text) ON COMMIT DROP;
CREATE TEMP TABLE ev_company ON COMMIT DROP AS
SELECT c.id, c.status, (SELECT o.id FROM offices o WHERE o.company_id = c.id AND o.is_head_office AND o.archived_at IS NULL) AS office_id,
       (SELECT r.id FROM roles r WHERE r.company_id = c.id AND r.key = 'demo_evaluator' AND r.archived_at IS NULL) AS role_id
  FROM companies c WHERE c.slug = :'evaluator_slug';
DO $$ BEGIN
  IF (SELECT count(*) FROM ev_company WHERE office_id IS NOT NULL AND role_id IS NOT NULL) <> 1 THEN
    RAISE EXCEPTION 'evaluator company, head office or demo_evaluator role missing: run bootstrap apply first';
  END IF;
  IF EXISTS (SELECT 1 FROM evaluators e JOIN roster r ON r.email = e.email) THEN
    RAISE EXCEPTION 'a fixed demo identity cannot be an evaluator';
  END IF;
  IF EXISTS (SELECT 1 FROM ev_company WHERE status <> 'read_only') THEN
    RAISE EXCEPTION 'the evaluator company is not read-only: refusing to grant evaluator access';
  END IF;
END $$;

WITH ins AS (
  INSERT INTO users (email, display_name, status, locale_code)
  SELECT e.email, e.name, 'pending', 'en' FROM evaluators e
  ON CONFLICT (email) DO NOTHING RETURNING email)
INSERT INTO sync_changes SELECT 'user ' || email || ' created' FROM ins;

WITH up AS (
  INSERT INTO company_memberships (company_id, user_id, role_id, membership_type, status, joined_at)
  SELECT ec.id, u.id, ec.role_id, 'staff', 'active', now()
    FROM evaluators e JOIN users u ON u.email = e.email CROSS JOIN ev_company ec
  ON CONFLICT (company_id, user_id) DO UPDATE
     SET role_id = EXCLUDED.role_id, membership_type = 'staff', status = 'active', mfa_required = false,
         contact_id = NULL, ended_at = NULL, updated_at = now(), version = company_memberships.version + 1
   WHERE (company_memberships.role_id, company_memberships.status, company_memberships.membership_type)
         IS DISTINCT FROM (EXCLUDED.role_id, 'active', 'staff')
  RETURNING user_id)
INSERT INTO sync_changes SELECT 'evaluator ' || u.email || ' active' FROM up JOIN users u ON u.id = up.user_id;

WITH ins AS (
  INSERT INTO membership_offices (company_id, membership_id, office_id, is_primary)
  SELECT ec.id, m.id, ec.office_id, true
    FROM ev_company ec JOIN company_memberships m ON m.company_id = ec.id AND m.role_id = ec.role_id
  ON CONFLICT DO NOTHING RETURNING membership_id)
INSERT INTO sync_changes SELECT 'office link ' || membership_id FROM ins;

WITH sus AS (
  UPDATE company_memberships m SET status = 'suspended', updated_at = now(), version = m.version + 1
    FROM ev_company ec, users u
   WHERE m.company_id = ec.id AND m.role_id = ec.role_id AND m.user_id = u.id AND m.status = 'active'
     AND u.email NOT IN (SELECT email FROM evaluators) AND u.email NOT IN (SELECT email FROM roster)
  RETURNING u.email)
INSERT INTO sync_changes SELECT 'evaluator ' || email || ' suspended' FROM sus;

SELECT COALESCE(string_agg(what, E'\n' ORDER BY what), 'no changes') AS evaluator_changes FROM sync_changes;
