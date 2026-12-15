BEGIN;
SELECT plan(5);

-- MAIR-1423: the prod GDPR simulation of Auth_API found the clear e-mail, names and phone number of
-- the users in users_audit_log.previous_data / new_data. The audit trigger copied the whole users
-- row; it now leaves the identity out and only names the identity columns an UPDATE changed.

INSERT INTO users (id, first_name, last_name, email, phone_number, phone_country, biography, job_title)
VALUES (9890, 'Auditqzxwv', 'Identityjkplm', 'audit.identity.qzxwv@example.com', '0612345678', 'FR',
        'Bio of Auditqzxwv', 'Agent of the audit');
UPDATE users SET email = 'audit.identity.new.qzxwv@example.com', last_name = 'Renamedjkplm', status = 'inactive'
 WHERE id = 9890;
UPDATE users SET status = 'active' WHERE id = 9890;
DELETE FROM v_users_active WHERE id = 9890;

SELECT is(
    (SELECT count(*)::int FROM users_audit_log WHERE user_id = 9890),
    4,
    'the creation, the two updates and the archiving are still audited');

SELECT is(
    (SELECT count(*)::int FROM users_audit_log
      WHERE user_id = 9890
        AND (coalesce(previous_data::TEXT, '') || new_data::TEXT) ~ '(qzxwv|jkplm|0612345678|Agent of the audit)'),
    0,
    'no audit row holds a name, an e-mail, a phone number, a biography or a job title of the user');

SELECT is(
    (SELECT new_data -> 'redacted_changes' FROM users_audit_log
      WHERE user_id = 9890 AND action_type = 'UPDATE' ORDER BY audit_id LIMIT 1),
    '["email", "last_name"]'::jsonb,
    'an UPDATE names the identity columns that changed, without their values');

SELECT ok(
    (SELECT NOT (new_data ? 'redacted_changes') FROM users_audit_log
      WHERE user_id = 9890 AND action_type = 'UPDATE' ORDER BY audit_id DESC LIMIT 1),
    'an UPDATE that changes no identity column adds no redacted_changes');

SELECT is(
    (SELECT (previous_data ->> 'status') || ' -> ' || (new_data ->> 'status') FROM users_audit_log
      WHERE user_id = 9890 AND action_type = 'UPDATE' ORDER BY audit_id DESC LIMIT 1),
    'inactive -> active',
    'the columns that are not identity keep their values before and after the change');

SELECT * FROM finish();
ROLLBACK;
