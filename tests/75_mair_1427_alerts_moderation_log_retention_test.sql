BEGIN;
SELECT plan(8);

-- MAIR-1427: session_security_alerts and messaging_moderation_log are deleted past their retention
-- period by fn_apply_retention_policies() and reported by fn_compliance_scan().

INSERT INTO users (id, first_name, last_name, email, password)
VALUES (14270, 'Retentionzq', 'Agent', 'mair1427.retention@example.com', NULL);
INSERT INTO session_security_alerts (session_id, user_id, level, ip_address, device_info, created_at)
VALUES ('00000000-0000-0000-0000-000000014270', 14270, 'certain', '203.0.113.27', 'old alert', now() - interval '2 years'),
       ('00000000-0000-0000-0000-000000014271', 14270, 'certain', '203.0.113.28', 'recent alert', now() - interval '1 month');
INSERT INTO messaging_moderation_log (action, conversation_id, message_id, content, performed_by, performed_at)
VALUES ('DELETE_MESSAGE', 14270, 1427001, 'old content', 14270, now() - interval '4 years'),
       ('DELETE_MESSAGE', 14270, 1427002, 'recent content', 14270, now() - interval '1 month');

-- Tests 1-2: the policies delete.
SELECT is((SELECT strategy::TEXT FROM retention_policies WHERE table_name = 'session_security_alerts'),
          'DELETE', 'mair_1427 session_security_alerts is deleted past its period');
SELECT is((SELECT strategy::TEXT FROM retention_policies WHERE table_name = 'messaging_moderation_log'),
          'DELETE', 'mair_1427 messaging_moderation_log is deleted past its period');

-- Tests 3-4: the scan reports the old rows.
SELECT ok(EXISTS (SELECT 1 FROM fn_compliance_scan() WHERE kind = 'retention_overdue' AND location = 'session_security_alerts' AND rows >= 1),
          'mair_1427 the scan reports an alert past its period');
SELECT ok(EXISTS (SELECT 1 FROM fn_compliance_scan() WHERE kind = 'retention_overdue' AND location = 'messaging_moderation_log' AND rows >= 1),
          'mair_1427 the scan reports a moderation row past its period');

-- Tests 5-6: one run, which reports what it deleted (a second run would find nothing left).
CREATE TEMP TABLE mair_1427_run AS SELECT table_name, affected FROM fn_apply_retention_policies();
SELECT cmp_ok((SELECT affected FROM mair_1427_run WHERE table_name = 'session_security_alerts'),
              '>=', 1::BIGINT, 'mair_1427 the run deletes the alerts older than the period');
SELECT cmp_ok((SELECT affected FROM mair_1427_run WHERE table_name = 'messaging_moderation_log'),
              '>=', 1::BIGINT, 'mair_1427 the run deletes the moderation rows older than the period');

-- Tests 7-8: the old rows are gone, the recent ones kept.
SELECT is((SELECT array_agg(device_info) FROM session_security_alerts WHERE user_id = 14270),
          ARRAY['recent alert'], 'mair_1427 only the recent alert is kept');
SELECT is((SELECT array_agg(content) FROM messaging_moderation_log WHERE conversation_id = 14270),
          ARRAY['recent content'], 'mair_1427 only the recent moderation row is kept');

SELECT * FROM finish();
ROLLBACK;
