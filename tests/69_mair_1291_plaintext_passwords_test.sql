BEGIN;
SELECT plan(2);

-- MAIR-1291: the authentication API refuses every stored password that is not an argon2id hash,
-- so mair-1291-01 cleared the legacy plaintext ones and validated the guard. The clearing of an
-- existing plaintext row is checked by the upgrade test (account 105 of tests/upgrade/seed.sql).

SELECT ok(
    (SELECT convalidated FROM pg_constraint WHERE conname = 'chk_users_password_hashed'),
    'mair-1291-01 validates chk_users_password_hashed'
);

SELECT is_empty(
    $$SELECT id FROM users
       WHERE password IS NOT NULL
         AND password !~ '^\$argon2id\$v=\d+\$m=\d+,t=\d+,p=\d+\$[A-Za-z0-9+/]+\$[A-Za-z0-9+/]+$'$$,
    'mair-1291-01 leaves no stored password that is not an argon2id hash'
);

SELECT * FROM finish();
ROLLBACK;
