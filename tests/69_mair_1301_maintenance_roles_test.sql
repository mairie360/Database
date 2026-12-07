BEGIN;
SELECT plan(14);

-- MAIR-1301: the Postgres exporter and the retention CronJob of Devops/Deploiment get their own
-- login roles (security/maintenance_roles.sql) instead of the postgres superuser.
-- The migration is run with -Dmetrics_exporter_password / -Dretention_job_password in
-- docker-compose-test.yml.

-- Runs `p_sql` as `p_role` and returns 'ok' or the SQLSTATE it raised.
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

-- Test 1
SELECT is(
    (SELECT count(*)::INT FROM pg_roles
     WHERE rolname IN ('metrics_exporter', 'retention_job')
       AND rolcanlogin
       AND NOT rolsuper AND NOT rolcreaterole AND NOT rolcreatedb
       AND NOT rolreplication AND NOT rolbypassrls),
    2,
    'MAIR-1301: metrics_exporter and retention_job are login roles without any administration attribute'
);

-- Test 2
SELECT is(
    (SELECT count(*)::INT FROM pg_authid
     WHERE rolname IN ('metrics_exporter', 'retention_job')
       AND rolpassword LIKE 'SCRAM-SHA-256$%'),
    2,
    'MAIR-1301: the -D<role>_password parameters were applied'
);

---
--- metrics_exporter: pg_monitor, nothing of the schema
---

-- Test 3
SELECT ok(pg_has_role('metrics_exporter', 'pg_monitor', 'USAGE'),
    'MAIR-1301: metrics_exporter uses the privileges of pg_monitor');

-- Test 4
SELECT is(pg_temp.run_as('metrics_exporter', 'SELECT count(*) FROM pg_stat_activity'), 'ok',
    'MAIR-1301: metrics_exporter reads the statistics views');

-- Test 5
SELECT is(pg_temp.run_as('metrics_exporter', 'SELECT setting FROM pg_settings WHERE name = ''data_directory'''), 'ok',
    'MAIR-1301: metrics_exporter reads the settings the exporter collects');

-- Test 6
SELECT is(pg_temp.run_as('metrics_exporter', 'SELECT 1 FROM users LIMIT 1'), '42501',
    'MAIR-1301: metrics_exporter cannot read the users table');

-- Test 7
SELECT is(pg_temp.run_as('metrics_exporter', 'SELECT * FROM fn_apply_retention_policies()'), '42501',
    'MAIR-1301: metrics_exporter cannot run the retention');

-- Test 8
SELECT ok(NOT pg_has_role('metrics_exporter', 'pg_read_all_data', 'USAGE'),
    'MAIR-1301: metrics_exporter is not given pg_read_all_data');

---
--- retention_job: the retention policies and the retention function only
---

-- Test 9
SELECT is(pg_temp.run_as('retention_job',
    'UPDATE retention_policies SET retention_period = retention_period WHERE table_name = ''access_logs'''), 'ok',
    'MAIR-1301: retention_job sets the retention period of a policy');

-- Test 10
SELECT is(pg_temp.run_as('retention_job', 'SELECT * FROM fn_apply_retention_policies()'), 'ok',
    'MAIR-1301: retention_job runs fn_apply_retention_policies()');

-- Test 11
SELECT is(pg_temp.run_as('retention_job',
    'UPDATE retention_policies SET strategy = strategy WHERE table_name = ''access_logs'''), '42501',
    'MAIR-1301: retention_job cannot change the strategy of a policy');

-- Test 12
SELECT is(pg_temp.run_as('retention_job', 'DELETE FROM users WHERE false'), '42501',
    'MAIR-1301: retention_job cannot delete from a table itself');

-- Test 13
SELECT is(pg_temp.run_as('retention_job', 'SELECT fn_ensure_access_logs_partitions(0)'), '42501',
    'MAIR-1301: retention_job cannot run the other maintenance function');

-- Test 14
SELECT ok(NOT pg_has_role('retention_job', 'pg_monitor', 'MEMBER'),
    'MAIR-1301: retention_job is not a monitoring role');

SELECT * FROM finish();
ROLLBACK;
