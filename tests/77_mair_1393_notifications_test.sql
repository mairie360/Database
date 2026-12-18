BEGIN;
SELECT plan(24);

-- Centralized notifications (releases/v4.2.0/08, MAIR-1393): one row per notification an agent has
-- not consumed yet, written by the business API, purged once read or past 90 days, erased with the
-- account.

CREATE FUNCTION pg_temp.run_as(p_role TEXT, p_sql TEXT) RETURNS TEXT AS $$
DECLARE
    v_result TEXT := 'ok';
BEGIN
    EXECUTE format('SET LOCAL ROLE %I', p_role);
    BEGIN
        EXECUTE p_sql;
    EXCEPTION WHEN OTHERS THEN
        v_result := SQLSTATE;
    END;
    RESET ROLE;
    RETURN v_result;
END;
$$ LANGUAGE plpgsql;

INSERT INTO users (id, first_name, last_name, email, password)
VALUES
    (13930, 'Nina', 'Recipient', 'nina.recipient@mair1393.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g'),
    (13931, 'Omar', 'Actor', 'omar.actor@mair1393.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g'),
    (13932, 'Paul', 'Admin', 'paul.admin@mair1393.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g');
-- anonymize_user() hands the objects of the erased user over to another administrator.
INSERT INTO user_roles (user_id, role_id) SELECT 13932, id FROM roles WHERE name = 'Admin';

-- Tests 1-3: the table and its indexes
SELECT has_table('notifications');
SELECT has_index('notifications', 'idx_notifications_recipient_created', 'MAIR-1393 the list of an agent is indexed');
SELECT has_index('notifications', 'idx_notifications_recipient_unread', 'MAIR-1393 the unread ones are indexed');

-- Test 4: the business API writes a notification
SELECT is(
    pg_temp.run_as('mairie360_api',
        $$INSERT INTO notifications (recipient_id, type, actor_id, target, email_status)
          VALUES (13930, 'task_assigned', 13931, '{"kind": "task", "id": 7, "project_id": 3, "title": "Préparer le conseil"}', 'pending')$$),
    'ok',
    'MAIR-1393 mairie360_api writes a notification'
);

-- Tests 5-9: what the table refuses
SELECT throws_ok(
    $$INSERT INTO notifications (recipient_id, type, target) VALUES (13930, 'newsletter', '{"kind": "news"}')$$,
    '23514', NULL, 'MAIR-1393 an unknown type is refused'
);
SELECT throws_ok(
    $$INSERT INTO notifications (recipient_id, type, target) VALUES (13930, 'mention', '{"id": 1}')$$,
    '23514', NULL, 'MAIR-1393 a target says what it points to'
);
SELECT throws_ok(
    $$INSERT INTO notifications (recipient_id, type, actor_id, target)
      VALUES (13930, 'mention', 13930, '{"kind": "message", "id": 1, "chat_id": 2}')$$,
    '23514', NULL, 'MAIR-1393 nobody notifies themselves'
);
SELECT throws_ok(
    $$INSERT INTO notifications (recipient_id, type, target, email_status) VALUES (13930, 'mention', '{"kind": "message"}', 'sent')$$,
    '23514', NULL, 'MAIR-1393 a sent e-mail carries its sending time'
);
SELECT throws_ok(
    $$INSERT INTO notifications (recipient_id, type, target, email_status) VALUES (13930, 'mention', '{"kind": "message"}', 'queued')$$,
    '23514', NULL, 'MAIR-1393 an unknown e-mail status is refused'
);

-- Test 10: one notification per sign-in alert, whichever instance writes it first
INSERT INTO notifications (recipient_id, type, target)
VALUES (13930, 'login_alert', '{"kind": "session", "alert_id": 42, "level": "certain"}');
SELECT throws_ok(
    $$INSERT INTO notifications (recipient_id, type, target)
      VALUES (13930, 'login_alert', '{"kind": "session", "alert_id": 42, "level": "certain"}')$$,
    '23505', NULL, 'MAIR-1393 a sign-in alert gives one notification'
);

-- Tests 11-12: the e-mail frequency and the training setting of the agent
SELECT lives_ok(
    $$INSERT INTO user_notification_settings (user_id, email_frequency, training) VALUES (13930, 'daily', TRUE)$$,
    'MAIR-1393 an agent chooses a daily digest'
);
SELECT throws_ok(
    $$UPDATE user_notification_settings SET email_frequency = 'weekly' WHERE user_id = 13930$$,
    '23514', NULL, 'MAIR-1393 an unknown e-mail frequency is refused'
);

-- Tests 13-15: consuming deletes, the API reads and purges
SELECT is(
    pg_temp.run_as('mairie360_api',
        $$DELETE FROM notifications WHERE recipient_id = 13930 AND type = 'login_alert'$$),
    'ok',
    'MAIR-1393 mairie360_api consumes (deletes) a notification'
);
INSERT INTO notifications (recipient_id, type, actor_id, target, created_at, read_at) VALUES
    (13930, 'mention', 13931, '{"kind": "message", "id": 1, "chat_id": 2}', now(), now()),
    (13930, 'event_invited', 13931, '{"kind": "event", "id": 5, "title": "Réunion"}', now() - interval '91 days', NULL),
    (13930, 'training_reminder', 13931, '{"kind": "course", "id": 9, "title": "RGPD"}', now() - interval '89 days', NULL);
SELECT is(
    (SELECT rows FROM fn_compliance_scan() WHERE kind = 'retention_overdue' AND location = 'notifications'),
    1::BIGINT,
    'MAIR-1393 the compliance scan reports a notification older than 90 days'
);
SELECT is(
    pg_temp.run_as('mairie360_api', $$SELECT fn_purge_notifications()$$),
    'ok',
    'MAIR-1393 mairie360_api runs the purge'
);
SELECT set_eq(
    $$SELECT type FROM notifications WHERE recipient_id = 13930$$,
    ARRAY['task_assigned', 'training_reminder'],
    'MAIR-1393 the purge removed the read one and the one past 90 days, nothing else'
);

-- Test 17: the retention run purges them too
INSERT INTO notifications (recipient_id, type, target, created_at)
VALUES (13930, 'mention', '{"kind": "message", "id": 3, "chat_id": 2}', now() - interval '100 days');
SELECT is(
    (SELECT affected FROM fn_apply_retention_policies() WHERE table_name = 'notifications'),
    1::BIGINT,
    'MAIR-1393 the retention run purges the notifications past 90 days'
);

-- Tests 18-19: the export lists them, received and caused
SELECT is(
    jsonb_array_length(export_user_data(13930) -> 'data' -> 'notifications.recipient_id'),
    2,
    'MAIR-1393 the export lists the notifications of the agent'
);
SELECT is(
    jsonb_array_length(export_user_data(13931) -> 'data' -> 'notifications.actor_id'),
    2,
    'MAIR-1393 the export lists the notifications the agent caused'
);

-- Tests 20-22: erasure. The notifications of the erased agent go, the ones it caused lose their author.
SELECT anonymize_user(13930);
SELECT is(
    (SELECT count(*)::INT FROM notifications WHERE recipient_id = 13930),
    0,
    'MAIR-1393 the notifications of an erased agent are deleted'
);
INSERT INTO notifications (recipient_id, type, actor_id, target)
VALUES (13932, 'mention', 13931, '{"kind": "message", "id": 4, "chat_id": 2}');
SELECT anonymize_user(13931);
SELECT is(
    (SELECT actor_id FROM notifications WHERE recipient_id = 13932),
    NULL,
    'MAIR-1393 a notification caused by an erased agent loses its author'
);
SELECT is_empty(
    $$SELECT * FROM fn_compliance_scan() WHERE location LIKE 'notifications%'$$,
    'MAIR-1393 the scan finds nothing left after the erasure'
);

-- Tests 23-24: what a writer that raced the erasure leaves, the compliance purge removes
INSERT INTO notifications (recipient_id, type, actor_id, target)
VALUES (13930, 'mention', 13932, '{"kind": "message", "id": 5, "chat_id": 2}'),
       (13932, 'mention', 13931, '{"kind": "message", "id": 6, "chat_id": 2}');
SELECT set_eq(
    $$SELECT location, rows FROM fn_compliance_scan() WHERE location LIKE 'notifications%'$$,
    $$VALUES ('notifications.recipient_id', 1::BIGINT), ('notifications.actor_id', 1::BIGINT)$$,
    'MAIR-1393 the scan reports a notification left to and by an anonymized account'
);
SELECT set_eq(
    $$SELECT location, rows FROM fn_purge_erased_user_data() WHERE location LIKE 'notifications%'$$,
    $$VALUES ('notifications.recipient_id', 1::BIGINT), ('notifications.actor_id', 1::BIGINT)$$,
    'MAIR-1393 the compliance purge removes and clears them'
);

SELECT * FROM finish();
ROLLBACK;
