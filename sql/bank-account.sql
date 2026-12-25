-- One fictional client account per demo company, the only record the demo creates outside
-- the EstatePro API: this release has no API for bank accounts ("managed in Finance", Phase 9),
-- yet every receipt names the account it was paid into. No account number, no last four
-- digits, no provider: nothing real. Inserted as the runtime role estatepro_app with the
-- company set, so row-level security and every constraint and trigger apply as for the API.
-- Idempotent. Runs inside bootstrap.sh's single transaction (psql vars guided_slug, evaluator_slug).
SELECT id AS guided_id FROM companies WHERE slug = :'guided_slug' \gset
SELECT id AS evaluator_id FROM companies WHERE slug = :'evaluator_slug' \gset

SET LOCAL ROLE estatepro_app;

SELECT set_config('app.company_id', :'guided_id', true) \g /dev/null
INSERT INTO bank_accounts (company_id, name, account_purpose, account_type, country_code, currency_code)
SELECT app.current_company_id(), 'Client account (fictional, demo only)', 'client_money', 'bank', 'GH', 'GHS'
 WHERE NOT EXISTS (SELECT 1 FROM bank_accounts WHERE name = 'Client account (fictional, demo only)')
RETURNING 'bank account created @ ' || :'guided_slug';

SELECT set_config('app.company_id', :'evaluator_id', true) \g /dev/null
INSERT INTO bank_accounts (company_id, name, account_purpose, account_type, country_code, currency_code)
SELECT app.current_company_id(), 'Client account (fictional, demo only)', 'client_money', 'bank', 'GH', 'GHS'
 WHERE NOT EXISTS (SELECT 1 FROM bank_accounts WHERE name = 'Client account (fictional, demo only)')
RETURNING 'bank account created @ ' || :'evaluator_slug';

RESET ROLE;
