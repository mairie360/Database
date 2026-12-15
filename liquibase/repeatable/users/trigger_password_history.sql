-- Password history (MAIR-1415, releases/v4.2.0): every change of users.password keeps the hash it
-- replaces in password_history, then only the five most recent rows of the account are kept. The
-- authentication API reads them to refuse a password used recently.
--
-- AFTER UPDATE OF password, whichever role writes the column (auth_api, mairie360_api, core_api):
-- SECURITY DEFINER, since no API role may write password_history. Nothing is kept when the old
-- value is not an argon2id hash (no password yet, or a legacy plaintext the login path is
-- migrating: never store a clear value) or when the password does not change.
-- anonymize_user() clears the password, then deletes the history of the account.
CREATE OR REPLACE FUNCTION fn_users_password_history()
RETURNS TRIGGER AS $$
BEGIN
    INSERT INTO password_history (user_id, password, created_at)
    VALUES (NEW.id, OLD.password, clock_timestamp());

    DELETE FROM password_history
    WHERE user_id = NEW.id
      AND id NOT IN (SELECT h.id FROM password_history h
                     WHERE h.user_id = NEW.id
                     ORDER BY h.created_at DESC, h.id DESC
                     LIMIT 5);
    RETURN NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
REVOKE ALL ON FUNCTION fn_users_password_history() FROM PUBLIC;

DROP TRIGGER IF EXISTS tr_users_password_history ON users;
CREATE TRIGGER tr_users_password_history
    AFTER UPDATE OF password ON users
    FOR EACH ROW
    WHEN (OLD.password IS DISTINCT FROM NEW.password
          AND OLD.password ~ '^\$argon2id\$v=\d+\$m=\d+,t=\d+,p=\d+\$[A-Za-z0-9+/]+\$[A-Za-z0-9+/]+$')
    EXECUTE FUNCTION fn_users_password_history();
