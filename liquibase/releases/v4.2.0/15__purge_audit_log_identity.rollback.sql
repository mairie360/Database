-- Irreversible by design (MAIR-1467): the purged identity values are not kept anywhere, and must
-- never come back into users_audit_log. Rolling the release back leaves the rows purged.
SELECT 1;
