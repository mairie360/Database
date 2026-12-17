-- MAIR-1427 (audit 11/12, METIER-009): two tables of personal data had no retention period.
-- session_security_alerts (address and device of a suspicious session) is kept 1 year, like
-- connection_logs; messaging_moderation_log (snapshot of a deleted message, who deleted it) is
-- kept 3 years. fn_apply_retention_policies() deletes the rows past the period and
-- fn_compliance_scan() reports them. The periods stay the instance's (retention_policies).
INSERT INTO retention_policies (table_name, retention_period, strategy) VALUES
('session_security_alerts', '1 year', 'DELETE'),
('messaging_moderation_log', '3 years', 'DELETE')
ON CONFLICT (table_name) DO NOTHING;
