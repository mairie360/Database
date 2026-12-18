-- Retention of the notifications (MAIR-1393): a notification the agent has read is not kept, and
-- none is kept longer than 90 days, read or not. Called periodically by the business API (its
-- notification module) and by fn_apply_retention_policies(), so that the retention run purges them
-- even while no API instance runs. Returns the number of rows deleted.
CREATE OR REPLACE FUNCTION fn_purge_notifications()
RETURNS BIGINT AS $$
DECLARE
    v_deleted BIGINT;
BEGIN
    DELETE FROM notifications
    WHERE read_at IS NOT NULL OR created_at < now() - interval '90 days';
    GET DIAGNOSTICS v_deleted = ROW_COUNT;
    RETURN v_deleted;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION fn_purge_notifications() FROM PUBLIC;
