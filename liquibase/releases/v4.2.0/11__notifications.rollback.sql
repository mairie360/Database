-- The purge (repeatable/notifications/fn_purge_notifications.sql) reads the table: dropped with it,
-- recreated by the next update of a release that has it.
DROP FUNCTION IF EXISTS fn_purge_notifications();
DROP TABLE IF EXISTS notifications;
ALTER TABLE user_notification_settings DROP CONSTRAINT IF EXISTS chk_user_notification_settings_email_frequency;
ALTER TABLE user_notification_settings DROP COLUMN IF EXISTS training;
ALTER TABLE user_notification_settings DROP COLUMN IF EXISTS email_frequency;
