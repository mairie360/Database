-- Centralized notifications of the agents (MAIR-1393, epic MAIR-1392). Expand only.
--
-- One row per notification an agent has not consumed yet: somebody mentioned them, assigned them a
-- task, invited them to an event, a mandatory course waits for them, or an unusual sign-in happened on
-- their account. The business API writes the row in the transaction of the action that causes it
-- (notification::emit), never through a trigger: the author and the intent are known there.
--
--   recipient_id   the agent notified; the rows go with the account (ON DELETE CASCADE, and
--                  anonymize_user()).
--   type           one of the five types of the first version.
--   actor_id       the agent whose action caused it, NULL for the system (a sign-in alert) or once
--                  that agent is erased (anonymize_user() clears it, ON DELETE SET NULL).
--   target         what the notification points to: {"kind": ..., "id": ..., plus the ids of the
--                  containers (project_id, chat_id) and a title kept for the label}. Never a body.
--   read_at        set when the agent has seen it without consuming it. Consuming a notification
--                  deletes it: a read row is purged by fn_purge_notifications().
--   email_*        delivery by e-mail, decided by the recipient's settings when the row is written:
--                  `none` (not to send), `pending` (the API's mailer sends it, at once or in a digest),
--                  `sent`, `failed` (after its bounded retries).
--
-- No row lives longer than 90 days (fn_purge_notifications(), called by the API and by the
-- retention run).
CREATE TABLE IF NOT EXISTS notifications (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    recipient_id INT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    type TEXT NOT NULL,
    actor_id INT REFERENCES users (id) ON DELETE SET NULL,
    target JSONB NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    read_at TIMESTAMPTZ,
    email_status TEXT NOT NULL DEFAULT 'none',
    email_attempts SMALLINT NOT NULL DEFAULT 0,
    email_last_attempt_at TIMESTAMPTZ,
    email_sent_at TIMESTAMPTZ,
    CONSTRAINT chk_notifications_type
        CHECK (type IN ('mention', 'task_assigned', 'event_invited', 'training_reminder', 'login_alert')),
    CONSTRAINT chk_notifications_target
        CHECK (jsonb_typeof(target) = 'object' AND coalesce(jsonb_typeof(target -> 'kind'), '') = 'string'),
    CONSTRAINT chk_notifications_not_self
        CHECK (actor_id IS NULL OR actor_id <> recipient_id),
    CONSTRAINT chk_notifications_email_status
        CHECK (email_status IN ('none', 'pending', 'sent', 'failed')),
    CONSTRAINT chk_notifications_email_attempts
        CHECK (email_attempts >= 0),
    CONSTRAINT chk_notifications_email_sent
        CHECK ((email_status = 'sent') = (email_sent_at IS NOT NULL))
);

-- The list of an agent, newest first, and its unread count.
CREATE INDEX IF NOT EXISTS idx_notifications_recipient_created
    ON notifications (recipient_id, created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_notifications_recipient_unread
    ON notifications (recipient_id) WHERE read_at IS NULL;
-- The mailer's queue.
CREATE INDEX IF NOT EXISTS idx_notifications_email_pending
    ON notifications (recipient_id, id) WHERE email_status = 'pending';
-- Foreign key to users, and the purge by age.
CREATE INDEX IF NOT EXISTS idx_notifications_actor_id ON notifications (actor_id);
CREATE INDEX IF NOT EXISTS idx_notifications_created_at ON notifications (created_at);
-- A sign-in alert is turned into one notification, whichever API instance hears of it first.
CREATE UNIQUE INDEX IF NOT EXISTS uq_notifications_login_alert
    ON notifications (recipient_id, ((target ->> 'alert_id')))
    WHERE type = 'login_alert';

-- E-mail frequency of the notifications (NULL = the application default, immediate) and the setting
-- of the training reminders, next to the other domains (messages, projects, calendar).
ALTER TABLE user_notification_settings ADD COLUMN IF NOT EXISTS email_frequency TEXT;
ALTER TABLE user_notification_settings ADD COLUMN IF NOT EXISTS training BOOLEAN;
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_user_notification_settings_email_frequency') THEN
        ALTER TABLE user_notification_settings ADD CONSTRAINT chk_user_notification_settings_email_frequency
            CHECK (email_frequency IS NULL OR email_frequency IN ('immediate', 'hourly', 'daily'));
    END IF;
END;
$$;
