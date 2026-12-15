-- Password history of the accounts (MAIR-1415, epic MAIR-1414). Expand only.
--
-- The authentication API refuses a new password equal to the current one or to one of the last
-- five it replaced (forced change of a first connection, reset). password_history keeps those
-- replaced passwords: the argon2id hash only, never a clear value (same check as
-- chk_users_password_hashed), with the time it was replaced. The rows are written by the trigger
-- tr_users_password_history (repeatable/users/trigger_password_history.sql), whichever API changes
-- users.password, and only the five most recent are kept per account. Only auth_api reads the
-- table; no API role writes it. The rows go with the account (ON DELETE CASCADE, and
-- anonymize_user()). No backfill: the history starts with the first change after this release.
CREATE TABLE IF NOT EXISTS password_history (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id INT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    password TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT chk_password_history_password_hashed
        CHECK (password ~ '^\$argon2id\$v=\d+\$m=\d+,t=\d+,p=\d+\$[A-Za-z0-9+/]+\$[A-Za-z0-9+/]+$')
);
CREATE INDEX IF NOT EXISTS idx_password_history_user_created
    ON password_history (user_id, created_at DESC, id DESC);
