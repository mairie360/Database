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

-- On an instance migrated from a release older than v3.4.0, the audit trigger still installed at
-- this point is the one that copied whole rows: the UPDATE above has just written the cleared
-- plaintext passwords into users_audit_log. Remove them again, like the purge of mair-286-01 (the
-- append-only guard is lifted for this UPDATE only).
DO $$
DECLARE
    v_excluded CONSTANT TEXT[] := ARRAY['password', 'photo'];
    v_has_guard BOOLEAN := EXISTS (
        SELECT 1 FROM pg_trigger
         WHERE tgrelid = 'public.users_audit_log'::regclass AND tgname = 'tr_immutable_audit');
BEGIN
    IF v_has_guard THEN
        ALTER TABLE users_audit_log DISABLE TRIGGER tr_immutable_audit;
    END IF;

    UPDATE users_audit_log
       SET previous_data = previous_data - v_excluded,
           new_data = new_data - v_excluded
     WHERE previous_data ?| v_excluded OR new_data ?| v_excluded;

    IF v_has_guard THEN
        ALTER TABLE users_audit_log ENABLE TRIGGER tr_immutable_audit;
    END IF;
END;
$$;
