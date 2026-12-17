BEGIN;
SELECT plan(5);

SELECT has_index('public', 'user_backup_codes', 'idx_user_backup_codes_user_id', ARRAY['user_id'],
    'MAIR-1477: the backup codes are indexed by user');

SELECT is(
    (SELECT indpred IS NULL FROM pg_index WHERE indexrelid = 'public.idx_user_backup_codes_user_id'::regclass),
    true,
    'MAIR-1477: the index covers the used codes too'
);

-- The journey of the administration list: the last use of any code of one user, used codes included.
CREATE FUNCTION pg_temp.plan_of(query text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    line text;
    plan text := '';
BEGIN
    FOR line IN EXECUTE 'EXPLAIN ' || query LOOP
        plan := plan || line || E'\n';
    END LOOP;
    RETURN plan;
END
$$;

SET LOCAL enable_seqscan = off;
SELECT matches(
    pg_temp.plan_of('SELECT max(used_at) FROM user_backup_codes WHERE user_id = 1'),
    'idx_user_backup_codes_user_id',
    'MAIR-1477: reading every code of a user goes through the index'
);

SELECT is(current_setting('jit'), 'off', 'MAIR-1477: a new session of the database has JIT off');

SELECT ok(
    EXISTS (
        SELECT 1
        FROM pg_db_role_setting s
        JOIN pg_database d ON d.oid = s.setdatabase
        WHERE d.datname = current_database() AND s.setrole = 0 AND 'jit=off' = ANY (s.setconfig)
    ),
    'MAIR-1477: the setting is carried by the database, not by the server configuration'
);

SELECT * FROM finish();
ROLLBACK;
