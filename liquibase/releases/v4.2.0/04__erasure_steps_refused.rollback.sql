-- A refused erasure goes back to `failed`, the only state the previous release knows for it.
UPDATE erasure_steps SET status = 'failed' WHERE status = 'refused';
ALTER TABLE erasure_steps DROP CONSTRAINT IF EXISTS erasure_steps_status_check;
ALTER TABLE erasure_steps ADD CONSTRAINT erasure_steps_status_check
    CHECK (status IN ('pending', 'done', 'failed'));
