-- The platform staff identity that provisions the demo companies with EstatePro's own
-- provision-company command (which requires named platform staff). It has no sign-in:
-- no Keycloak account exists for it. Idempotent.
INSERT INTO users (email, display_name, status, locale_code)
VALUES ('provisioning@example.com', 'Demo provisioning (no sign-in)', 'active', 'en')
ON CONFLICT (email) DO NOTHING;
INSERT INTO platform_staff (user_id, role, is_active)
SELECT id, 'super_admin', true FROM users WHERE email = 'provisioning@example.com'
ON CONFLICT (user_id) DO NOTHING;
