-- Read-only consistency check of the demo companies against the roster and Keycloak's list
-- of evaluators still allowed (temp tables roster, evaluators). Prints one row per problem;
-- bootstrap.sh check fails if there is any. :reset_window = true while a reset runs (seed
-- memberships are then expected active).
WITH dc AS (
  SELECT c.id, c.slug, c.status, CASE c.slug WHEN :'guided_slug' THEN 'guided' ELSE 'evaluator' END AS variant
    FROM companies c WHERE c.slug IN (:'guided_slug', :'evaluator_slug')),
wanted AS (
  SELECT dc.id AS company_id, dc.slug, r.email, r.role_key, r.kind,
         CASE WHEN r.kind IN ('seed', 'verify') AND :'reset_window' <> 'true' THEN 'suspended' ELSE 'active' END AS status
    FROM roster r JOIN dc ON r.company = 'both' OR r.company = dc.variant
   WHERE r.kind IN ('staff', 'staff-mfa', 'seed', 'verify')),
actual AS (
  SELECT m.company_id, dc.slug, u.email, r.key AS role_key, m.status, m.mfa_required, r.is_system
    FROM company_memberships m JOIN dc ON dc.id = m.company_id JOIN users u ON u.id = m.user_id
    JOIN roles r ON r.id = m.role_id
   WHERE m.membership_type = 'staff' AND m.status <> 'ended'),
problems AS (
  SELECT 'company count ' || count(*) AS problem FROM dc HAVING count(*) <> 2
  UNION ALL
  SELECT 'company ' || slug || ' is ' || status FROM dc
   WHERE status <> CASE variant WHEN 'evaluator' THEN 'read_only' ELSE 'active' END
     AND NOT (:'reset_window' = 'true' AND variant = 'evaluator' AND status = 'active')
  UNION ALL
  SELECT 'missing membership ' || w.email || ' @ ' || w.slug FROM wanted w
   WHERE NOT EXISTS (SELECT 1 FROM actual a WHERE a.company_id = w.company_id AND a.email = w.email)
  UNION ALL
  SELECT 'membership ' || a.email || ' @ ' || a.slug || ': role ' || a.role_key || ' status ' || a.status
         || ', roster says ' || w.role_key || ' ' || w.status
    FROM actual a JOIN wanted w ON w.company_id = a.company_id AND w.email = a.email
   WHERE (a.role_key, a.status) IS DISTINCT FROM (w.role_key, w.status)
  UNION ALL
  SELECT 'membership ' || a.email || ' @ ' || a.slug || ': mfa_required ' || a.mfa_required
    FROM actual a JOIN wanted w ON w.company_id = a.company_id AND w.email = a.email
   WHERE a.mfa_required <> (w.kind = 'staff-mfa')
  UNION ALL
  SELECT 'unexpected ' || a.status || ' membership ' || a.email || ' @ ' || a.slug || ' (' || a.role_key || ')'
    FROM actual a
   WHERE a.status = 'active'
     AND NOT EXISTS (SELECT 1 FROM wanted w WHERE w.company_id = a.company_id AND w.email = a.email)
     AND NOT (a.role_key = 'demo_evaluator' AND a.email IN (SELECT email FROM evaluators))
  UNION ALL
  SELECT 'evaluator ' || a.email || ' has a ' || a.role_key || ' membership in the guided company'
    FROM actual a JOIN dc ON dc.id = a.company_id
   WHERE dc.variant = 'guided' AND a.email IN (SELECT email FROM evaluators)
  UNION ALL
  SELECT 'MFA role ' || a.role_key || ' held by ' || a.email || ' who does not enrol a second factor'
    FROM actual a
   WHERE a.role_key IN ('company_owner', 'office_admin', 'accountant')
     AND a.email NOT IN (SELECT email FROM roster WHERE kind = 'staff-mfa')
  UNION ALL
  SELECT 'role ' || r.key || ' @ ' || dc.slug || ' grants ' || rp.permission_key
    FROM roles r JOIN dc ON dc.id = r.company_id JOIN role_permissions rp ON rp.role_id = r.id
    JOIN permissions p ON p.key = rp.permission_key
   WHERE (r.key = 'demo_evaluator' AND (p.is_sensitive OR rp.permission_key NOT LIKE '%.view'
            OR rp.permission_key IN ('audit.view', 'billing.view', 'finance.view', 'privacy.view', 'kyc.view')))
      OR (r.key = 'demo_seed_cashier' AND rp.permission_key NOT IN
            ('company.view', 'contact.view', 'lease.view', 'rent.view', 'payment.record', 'payment.allocate'))
      OR (r.key = 'demo_seed_settings' AND rp.permission_key NOT IN ('company.view', 'settings.manage'))
  UNION ALL
  SELECT 'role demo_seed_cashier @ ' || dc.slug || ' has ' || count(rp.*) || ' permissions, expected 6'
    FROM dc JOIN roles r ON r.company_id = dc.id AND r.key = 'demo_seed_cashier'
    LEFT JOIN role_permissions rp ON rp.role_id = r.id
   GROUP BY dc.slug HAVING count(rp.*) <> 6
  UNION ALL
  SELECT 'role demo_seed_settings @ ' || dc.slug || ' has ' || count(rp.*) || ' permissions, expected 2'
    FROM dc JOIN roles r ON r.company_id = dc.id AND r.key = 'demo_seed_settings'
    LEFT JOIN role_permissions rp ON rp.role_id = r.id
   GROUP BY dc.slug HAVING count(rp.*) <> 2
  UNION ALL
  SELECT 'system role changed: ' || r.key FROM roles r WHERE r.is_system AND r.company_id IS NOT NULL)
SELECT problem FROM problems ORDER BY 1;
