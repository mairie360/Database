-- Legacy plaintext passwords (written before chk_users_password_hashed) are no longer accepted
-- by the authentication API: any stored value that is not an argon2id PHC hash is cleared, so
-- the account sets a new password through the e-mailed "forgotten password" link. Postgres cannot
-- compute argon2id, so the plaintext rows cannot be hashed here.
--
-- One row is left to the admin seed (repeatable/common/create_admin.sql): the template admin
-- account of instances created before MAIR-169 (id 1, template address, plaintext seed
-- password). The seed recognises it by that password to replace it with the real credentials,
-- or to refuse the migration without them, and hashes it on a dev database; it then validates
-- the guard.
UPDATE users
SET password = NULL
WHERE password IS NOT NULL
  AND password !~ '^\$argon2id\$v=\d+\$m=\d+,t=\d+,p=\d+\$[A-Za-z0-9+/]+\$[A-Za-z0-9+/]+$'
  AND NOT (
      id = 1
      AND email IN ('admin@example.invalid', 'template.email@gmail.com')
      AND password = 'password_template'
  );

-- With no legacy row left, the guard covers every row, not only the new writes.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM users
        WHERE password IS NOT NULL
          AND password !~ '^\$argon2id\$v=\d+\$m=\d+,t=\d+,p=\d+\$[A-Za-z0-9+/]+\$[A-Za-z0-9+/]+$'
    ) THEN
        ALTER TABLE users VALIDATE CONSTRAINT chk_users_password_hashed;
    ELSE
        RAISE NOTICE 'chk_users_password_hashed stays NOT VALID until the admin seed hashes or replaces the template account';
    END IF;
END;
$$;
