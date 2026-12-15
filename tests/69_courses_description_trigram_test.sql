BEGIN;
SELECT plan(3);

-- MAIR-1337: the e-learning search matches `title ILIKE '%term%' OR COALESCE(description, '')
-- ILIKE '%term%'`. Both sides need a trigram index, or the OR reads the whole courses table.

CREATE FUNCTION pg_temp.plan_of(p_sql TEXT) RETURNS TEXT AS $$
DECLARE
    v_line TEXT;
    v_plan TEXT := '';
BEGIN
    FOR v_line IN EXECUTE 'EXPLAIN (COSTS OFF) ' || p_sql LOOP
        v_plan := v_plan || v_line || E'\n';
    END LOOP;
    RETURN v_plan;
END;
$$ LANGUAGE plpgsql;

SELECT ok(
    EXISTS (SELECT 1 FROM pg_indexes
            WHERE tablename = 'courses' AND indexname = 'idx_courses_description_trgm'
              AND indexdef LIKE '%gin (COALESCE(description, ''''::text) gin_trgm_ops)%'),
    'courses carries a trigram index on COALESCE(description, '''')'
);

-- Sequential scans are disabled so the plan does not depend on the size of the test data.
SET LOCAL enable_seqscan = off;

SELECT alike(
    pg_temp.plan_of($$ SELECT id FROM courses
                       WHERE title ILIKE '%' || 'sécurité' || '%'
                          OR COALESCE(description, '') ILIKE '%' || 'sécurité' || '%' $$),
    '%idx_courses_description_trgm%',
    'The e-learning search plans its description side through idx_courses_description_trgm'
);
SELECT unalike(
    pg_temp.plan_of($$ SELECT id FROM courses
                       WHERE title ILIKE '%' || 'sécurité' || '%'
                          OR COALESCE(description, '') ILIKE '%' || 'sécurité' || '%' $$),
    '%Seq Scan on courses%',
    'The e-learning search no longer reads the whole courses table'
);

SELECT * FROM finish();
ROLLBACK;
