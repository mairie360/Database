-- Removes the sessions of a user when the account is archived.
--
-- SECURITY DEFINER: the API role that archives an account manages accounts, not sessions (the
-- business API may only revoke one, and never deletes any), so the cleanup runs with the rights
-- of the owner of the function, like the other triggers that reach another domain.
CREATE OR REPLACE FUNCTION fn_logout_user_on_archive()
RETURNS TRIGGER AS $$
BEGIN
    -- From not archived to archived.
    IF (OLD.is_archived = FALSE AND NEW.is_archived = TRUE) THEN
        DELETE FROM sessions WHERE user_id = NEW.id;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

DROP TRIGGER IF EXISTS tr_05_logout_on_archive ON users;
CREATE TRIGGER tr_05_logout_on_archive
    BEFORE UPDATE ON users
    FOR EACH ROW
    EXECUTE FUNCTION fn_logout_user_on_archive();
