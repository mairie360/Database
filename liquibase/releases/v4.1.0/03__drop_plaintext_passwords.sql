-- Legacy plaintext passwords (written before chk_users_password_hashed) are no longer accepted
-- by the authentication API: any stored value that is not an argon2id PHC hash is cleared, so
-- the account sets a new password through the e-mailed "forgotten password" link. Postgres cannot
-- compute argon2id, so the plaintext rows cannot be hashed here.
UPDATE users
SET password = NULL
WHERE password IS NOT NULL
  AND password !~ '^\$argon2id\$v=\d+\$m=\d+,t=\d+,p=\d+\$[A-Za-z0-9+/]+\$[A-Za-z0-9+/]+$';

-- No legacy row remains: the guard now covers every row, not only the new writes.
ALTER TABLE users VALIDATE CONSTRAINT chk_users_password_hashed;
