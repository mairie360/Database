-- Whether an account has a password, without the hash.
--
-- The business API shows an account as "invited" while it has no password yet, but its role has
-- no grant on `users.password`: only the authentication API reads a hash. This view runs with its
-- owner's rights (`security_invoker = false`) and exposes one boolean per account, so the business
-- role reads the state and nothing it could check a guess against.
CREATE OR REPLACE VIEW v_users_password_state
WITH (security_invoker = false) AS
SELECT id, password IS NOT NULL AS has_password
FROM users;
