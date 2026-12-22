-- One-off purge of the identity copied into users_audit_log (MAIR-1467, follow-up of MAIR-1423).
--
-- Until v4.1.1, fn_audit_and_mutate_user() copied the names, e-mail, phone number, biography and
-- job title of the account into previous_data / new_data on every write. The trigger now leaves
-- them out; this changeset removes the same keys from the rows written before, plus password and
-- photo, already purged by mair-286-01 (no effect when they are absent). Everything else in those
-- rows is kept, redacted_changes included: it holds the names of the changed columns, no value.
--
-- users_audit_log is append-only (tr_immutable_audit, fn_protect_audit_log.sql): the trigger is
-- disabled for this UPDATE only, in the same transaction, and enabled again before the commit.
-- On a new database the trigger does not exist yet (repeatable changesets run after the releases)
-- and there is nothing to purge.
--
-- Record for the mairies (processor's record, GDPR art. 30): the date of the purge on an instance
-- is DATABASECHANGELOG.DATEEXECUTED of changeset `mair-1467-01`, and the NOTICE below, in the logs
-- of the Liquibase job, gives the number of rows purged. See gdpr/purges.md.
DO $$
DECLARE
    -- The columns fn_audit_and_mutate_user() leaves out (`audit_log: false` in gdpr/inventory.yaml).
    v_excluded CONSTANT TEXT[] := ARRAY['password', 'photo', 'first_name', 'last_name', 'email',
                                        'phone_number', 'phone_country', 'biography', 'job_title'];
    v_has_guard BOOLEAN := EXISTS (
        SELECT 1 FROM pg_trigger
         WHERE tgrelid = 'public.users_audit_log'::regclass AND tgname = 'tr_immutable_audit');
    v_rows BIGINT;
BEGIN
    IF v_has_guard THEN
        ALTER TABLE users_audit_log DISABLE TRIGGER tr_immutable_audit;
    END IF;

    UPDATE users_audit_log
       SET previous_data = previous_data - v_excluded,
           new_data = new_data - v_excluded
     WHERE previous_data ?| v_excluded OR new_data ?| v_excluded;
    GET DIAGNOSTICS v_rows = ROW_COUNT;

    IF v_has_guard THEN
        ALTER TABLE users_audit_log ENABLE TRIGGER tr_immutable_audit;
    END IF;

    RAISE NOTICE 'MAIR-1467: identity removed from % row(s) of users_audit_log', v_rows;
END;
$$;
