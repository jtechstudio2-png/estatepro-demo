-- Opens or closes the reset window in the database (variable :state = active | suspended).
-- Used only by bin/reset-window.sh.
--   active:    seed and verification memberships active; the evaluator copy writable so the
--              reset can seed it. Refused if any evaluator (not a roster identity) holds an
--              active membership in this database: evaluators must never see a writable copy.
--   suspended: seed and verification memberships suspended; the evaluator copy read-only.
-- Identities come from the roster (temp table roster, kinds seed and verify), never a pattern.
DO $$
BEGIN
  IF current_setting('demo.state') = 'active' AND EXISTS (
       SELECT 1 FROM company_memberships m JOIN companies c ON c.id = m.company_id
         JOIN roles r ON r.id = m.role_id JOIN users u ON u.id = m.user_id
        WHERE c.slug = current_setting('demo.evaluator_slug') AND r.key = 'demo_evaluator'
          AND m.status = 'active' AND u.email NOT IN (SELECT email FROM roster)) THEN
    RAISE EXCEPTION 'active evaluator memberships exist in this database: refusing to make the evaluator copy writable';
  END IF;
END $$;

WITH m AS (
  UPDATE company_memberships cm SET status = :'state', updated_at = now(), version = cm.version + 1
    FROM users u, roster r, companies c
   WHERE cm.user_id = u.id AND u.email = r.email AND r.kind IN ('seed', 'verify')
     AND cm.company_id = c.id AND c.slug IN (:'guided_slug', :'evaluator_slug')
     AND cm.status IN ('active', 'suspended') AND cm.status <> :'state'
  RETURNING u.email)
SELECT 'seed memberships changed: ' || count(*) FROM m;

WITH c AS (
  UPDATE companies SET status = CASE :'state' WHEN 'active' THEN 'active' ELSE 'read_only' END,
                       updated_at = now(), version = version + 1
   WHERE slug = :'evaluator_slug' AND status <> CASE :'state' WHEN 'active' THEN 'active' ELSE 'read_only' END
  RETURNING status)
SELECT 'evaluator copy now ' || status FROM c;
