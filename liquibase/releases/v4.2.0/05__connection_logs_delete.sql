-- The connection log (IP address, device) is kept 1 year by default: no cold storage target exists,
-- so its rows past the period are deleted by fn_apply_retention_policies() instead of being kept
-- forever under a COLD_STORAGE strategy that was never applied. The period stays the instance's.
UPDATE retention_policies SET strategy = 'DELETE' WHERE table_name = 'connection_logs';
