UPDATE retention_policies SET strategy = 'COLD_STORAGE' WHERE table_name = 'users_audit_log';
