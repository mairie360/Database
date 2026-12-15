-- The audit log of the accounts is kept 10 years by default: no cold storage target exists, so its
-- rows past the period are deleted by fn_apply_retention_policies() (the append-only guard lets
-- that delete through for rows older than the cutoff only) instead of being kept forever under a
-- COLD_STORAGE strategy that was never applied. The period stays the instance's.
UPDATE retention_policies SET strategy = 'DELETE' WHERE table_name = 'users_audit_log';
