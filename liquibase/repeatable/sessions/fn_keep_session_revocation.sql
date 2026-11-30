-- A revoked session stays revoked.
--
-- Several API roles may write `sessions.revoked_at` (a logout, a session closed from the account or
-- the administration pages). A column privilege cannot tell "revoke" from "reopen": without this
-- trigger a role holding it could set the date back to NULL and bring a closed session back to
-- life, since session_state() only looks at the column. Once set, the date is kept, whatever the
-- statement asks: clearing it or moving it is ignored, not refused, so a second logout of the same
-- session still succeeds.
CREATE OR REPLACE FUNCTION fn_keep_session_revocation()
RETURNS TRIGGER AS $$
BEGIN
    IF OLD.revoked_at IS NOT NULL THEN
        NEW.revoked_at := OLD.revoked_at;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS tr_00_keep_session_revocation ON sessions;
CREATE TRIGGER tr_00_keep_session_revocation
    BEFORE UPDATE OF revoked_at ON sessions
    FOR EACH ROW
    EXECUTE FUNCTION fn_keep_session_revocation();
