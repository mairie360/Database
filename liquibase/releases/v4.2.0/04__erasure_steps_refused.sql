-- An erasure the compliance service refuses (seeded administrator, no other active administrator
-- to hand the objects over to) is recorded as `refused`: a terminal state, never retried, so that
-- no step outside the database runs for an account that will not be anonymized.
ALTER TABLE erasure_steps DROP CONSTRAINT IF EXISTS erasure_steps_status_check;
ALTER TABLE erasure_steps ADD CONSTRAINT erasure_steps_status_check
    CHECK (status IN ('pending', 'done', 'failed', 'refused'));
