-- SECURITY DEFINER: API roles have no access to users_audit_log (MAIR-114).
--
-- The audit log keeps the row before and after each change, without the columns that
-- gdpr/inventory.yaml marks `audit_log: false`: the password hash (a plaintext password before
-- MAIR-169) and the photo (MAIR-286), and the identity of the person (names, e-mail, phone,
-- biography, job title, MAIR-1423). users_audit_log is append-only and kept 10 years, and no API
-- reads it: a clear identity copied there stayed readable until the erasure. An UPDATE records
-- which excluded columns changed, never their values, in new_data.redacted_changes.
-- tests/40_gdpr_schema_test.sql checks this list against the inventory: add a column to both.
--
-- The actor and the reason come from two settings the writer sets for its transaction only
-- (`set_config(..., true)`): `myapp.current_user_id` (0 when unset) and `myapp.audit_reason`
-- (`reason`, NULL when unset), e.g. an administrator resetting the password of an account, a
-- change the row copies cannot show since the password is left out of them.
CREATE OR REPLACE FUNCTION fn_audit_and_mutate_user()
RETURNS TRIGGER AS $$
DECLARE
    v_action user_audit_action;
    v_user_id INT;
    v_reason TEXT;
    v_excluded CONSTANT TEXT[] := ARRAY['password', 'photo', 'first_name', 'last_name', 'email',
                                        'phone_number', 'phone_country', 'biography', 'job_title'];
    v_changed TEXT[];
BEGIN
    v_user_id := COALESCE(NULLIF(current_setting('myapp.current_user_id', true), ''), '0')::INT;
    v_reason := NULLIF(btrim(current_setting('myapp.audit_reason', true), E' \t\n\r\f\x0B'), '');

    IF (TG_OP = 'INSERT') THEN
        v_action := 'CREATE';
    ELSIF (TG_OP = 'UPDATE') THEN
        IF (OLD.is_archived = FALSE AND NEW.is_archived = TRUE) THEN v_action := 'ARCHIVE';
        ELSIF (OLD.is_archived = TRUE AND NEW.is_archived = FALSE) THEN v_action := 'RESTORE';
        ELSE v_action := 'UPDATE';
        END IF;
    END IF;

    IF (TG_OP = 'UPDATE') THEN
        SELECT array_agg(k ORDER BY k) INTO v_changed
          FROM unnest(v_excluded) AS k
         WHERE (to_jsonb(OLD) -> k) IS DISTINCT FROM (to_jsonb(NEW) -> k);
    END IF;

    INSERT INTO users_audit_log (user_id, action_type, action_by, previous_data, new_data, reason)
    VALUES (
        COALESCE(NEW.id, OLD.id),
        v_action,
        v_user_id,
        CASE WHEN TG_OP = 'UPDATE' THEN to_jsonb(OLD) - v_excluded ELSE NULL END,
        CASE WHEN v_changed IS NULL THEN to_jsonb(NEW) - v_excluded
             ELSE (to_jsonb(NEW) - v_excluded) || jsonb_build_object('redacted_changes', to_jsonb(v_changed)) END,
        v_reason
    );
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

DROP TRIGGER IF EXISTS tr_20_user_lifecycle_audit ON users;
CREATE TRIGGER tr_20_user_lifecycle_audit
    AFTER INSERT OR UPDATE ON users
    FOR EACH ROW EXECUTE FUNCTION fn_audit_and_mutate_user();
