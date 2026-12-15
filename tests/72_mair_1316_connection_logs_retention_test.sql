BEGIN;
SELECT plan(4);

-- The connection log (IP address, device) is deleted past its retention period by
-- fn_apply_retention_policies(), instead of being kept forever under a COLD_STORAGE strategy.

INSERT INTO users (id, first_name, last_name, email, password)
VALUES (13160, 'Connlogzq', 'Agent', 'mair1316.connlog@example.com', NULL);
INSERT INTO connection_logs (user_id, ip_address, device_info, timestamp, action_type)
VALUES (13160, '203.0.113.16', 'old device', now() - interval '2 years', 'LOGIN'),
       (13160, '203.0.113.17', 'recent device', now() - interval '1 month', 'LOGIN');

-- Test 1: the policy deletes.
SELECT is(
    (SELECT strategy::TEXT FROM retention_policies WHERE table_name = 'connection_logs'),
    'DELETE',
    'mair_1316 connection_logs is deleted past its period'
);

-- Test 2: the run reports what it deleted.
SELECT cmp_ok(
    (SELECT affected FROM fn_apply_retention_policies() WHERE table_name = 'connection_logs'),
    '>=',
    1::BIGINT,
    'mair_1316 the retention run deletes the connection log rows older than the period'
);

-- Tests 3-4: the old row is gone, the recent one kept.
SELECT is(
    (SELECT array_agg(device_info) FROM connection_logs WHERE user_id = 13160),
    ARRAY['recent device'],
    'mair_1316 only the recent connection log row of the agent is kept'
);
SELECT is_empty(
    $$SELECT * FROM fn_compliance_scan() WHERE kind = 'retention_overdue' AND location = 'connection_logs'$$,
    'mair_1316 the scan finds no connection log row past its period after the run'
);

SELECT * FROM finish();
ROLLBACK;
