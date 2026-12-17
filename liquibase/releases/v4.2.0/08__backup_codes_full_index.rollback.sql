DROP INDEX IF EXISTS idx_user_backup_codes_user_id;
CREATE INDEX idx_user_backup_codes_user_id ON user_backup_codes (user_id) WHERE used_at IS NULL;
